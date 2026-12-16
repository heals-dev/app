defmodule Healer.Healing do
  @moduledoc """
  From incident to treatment. Listens to incidents opening and updating
  (`[:healer, :incident, :opened | :updated]` telemetry) and, one at a time:

  1. skips the incident if a treatment for it is running or was proposed
     within the cooldown, or if the patient already has one running (one
     run by the patient's own app holds off only the app's own: see
     "In flight" below);
  2. asks the runbooks for a plan (`Healer.Healing.Runbooks`), given who
     sent the incident's signals in the health window; no plan, no
     treatment;
  3. binds the treatment to one connected probe session of the patient whose
     certificate is of the runbook's `executor` kind (the first that offers
     every step's remedy) and asks the policy gate
     (`Healer.Healing.Policy`) with the current verdict, *that session's*
     remedy descriptors, budgets and autonomy mode. The executor sends the
     steps only to that session; if it is gone, the steps fail;
  4. records the treatment with its decision, writes `proposed` to the intent
     log, and starts the executor when the decision is `:auto`. `:approve` and
     `:suggest` open an approval request (`Healer.Approvals`) and wait for
     people: through the approvals API, the `heals` CLI, a webhook callback,
     or `approve/2` and `deny/2` here. Every answer is decided here, one at a
     time, by the same rules.

  A human can also propose a treatment for an open incident no runbook
  treats (`propose/3`): the same gate, and it always waits for approval. This
  is where Phase 3's Planner will propose too.

  The runbooks are the config ones and the database ones
  (`Healer.Healing.Runbooks.all/0`). A learned runbook in `assist` never runs
  without approval, and the gate's own rules always apply
  (`Healer.Healing.Policy.tighten/2`). Each proposal carries advice from
  similar past incidents (`Healer.Learning.advice/1`), which the gate never
  reads. A treatment that ends (kept, rolled back, frozen) is announced with
  `[:healer, :treatment, :finished]` telemetry, for `Healer.Learning`.

  The heavy part of considering an incident (matching runbooks, evaluating
  the patient's contract, finding similar incidents) runs outside this
  process, in tasks (`Healer.Healing.Tasks`): at most `max_considering`
  (default 4) at a time and one per patient, so one patient's incidents never
  hold up another's, nor the approvals and sweeps this process serves. Only
  the short last step, re-checking and recording the proposal, runs here.
  A patient gets at most `limits.proposals_per_patient` proposals (default
  20, denied ones included) per executor in `limits.window_ms`; past that
  its incidents are skipped, so a flood of incidents can't grow the intent
  log without bound either. That room is shared fairly between the senders
  the proposals are charged to (`Healer.FairShare`): past it, a sender
  holding less than the room divided by the number of senders holding
  proposals still gets one, up to twice the room. A sender is charged at
  most `limits.proposals_per_principal` proposals (default 100) for all
  its patients and executors together in the same window, shared fairly
  between its patients the same way: a sender allowed for any patient
  can't make up patient names to get a room for each. The healer's own
  contract breaches are not one sender's and count per patient only.

  A proposal is recorded `void` first and takes its real state only once
  its `proposed` entry is in the intent log: an append that fails or times
  out leaves a void treatment, never one in flight that nothing runs.

  The kill switch (`kill_switch/2`) is set by its caller, not through this
  process's queue, so it applies at once; it is kept in the intent log and
  restored at boot (`Healer.Healing.IntentLog.last/1`).

  Budgets and the cooldown count a treatment from when it was approved
  (`started_at`), not from when it was proposed.

  In flight: a patient has at most one treatment running at a time, with
  one exception. A treatment run by the patient's own app (executor
  `patient`) doesn't hold off one by another executor (the operator probe,
  `probe`, an ingest-driven runbook): otherwise the app could delay its own
  isolation or rollback, even one a person approved, by answering its own
  steps slowly. The two may then run side by side, each through its own
  session and verified over its own senders; the outside one acts on the
  workload (pods, network) and the app's own may fail its verification and
  roll back, which is the safe way round. A treatment by any other executor
  still holds off every other, the app's own included, so two outside
  executors never act on a patient at once.

  Queued approvals: the approval that completes a request while the
  patient's executor is busy with another treatment (in flight, or in its
  settle window) is recorded and queued, at most
  `Healer.Approvals.max_queued/0` per patient. The request stays pending.
  When a treatment of the patient finishes, and at every approvals sweep,
  each queued request is taken in the order it was queued: still pending,
  in time and for the same plan (`Healer.Approvals.still_open/2`), its
  approvals still counting, then the gate's checks again. It starts if they
  pass, and waits if the executor is still busy or the bound probe is gone.
  A request that expired meanwhile expires as usual. If the gate refuses for
  another reason (kill switch, frozen, budget, verdict), the request is void
  with that reason: nothing runs on an approval the situation has moved past.
  Anyone may still deny a queued request.

  Config: `config :healer, :healing` (window, settle and step timings,
  `mode`, per-patient `modes`, `kill_switch`, `limits`, `cooldown_ms`,
  `max_considering`).
  """
  use GenServer

  require Logger

  import Ecto.Query

  alias Healer.Approvals
  alias Healer.Approvals.{Approvers, Channel, Request}
  alias Healer.Grants

  alias Healer.Healing.{
    Evidence,
    Executor,
    Health,
    IntentEntry,
    IntentLog,
    Policy,
    Runbooks,
    Security,
    Signer,
    Treatment
  }

  alias Healer.Incidents.{Incident, SignalEvent}
  alias Healer.Ingest.Throttle
  alias Healer.Learning
  alias Healer.LogText
  alias Healer.ProbeLink.TLS
  alias Healer.Repo
  alias Heals.V1

  @active ~w(approved applying verifying rolling_back)
  @waiting ~w(awaiting_approval suggested)
  # Ended without running, by people or by time: the incident waits out the
  # cooldown from when that happened before a new proposal.
  # Never ran: refused, unanswered, void, or a dry run (heal mode dry_run:
  # what would have run is recorded, nothing is sent).
  @unrun ~w(denied expired void dry_run)
  @events [[:healer, :incident, :opened], [:healer, :incident, :updated]]

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Approves a treatment waiting for people, from the healer's shell, as the
  named approver `by:` (an approver id, `Healer.Approvals.Approvers`; it must
  hold the `approve` role for the patient). The same rules as every other
  channel apply (`Healer.Approvals`): not the proposer, not twice, the exact
  steps (`steps_hash:` optionally pins the hash you were shown).

  When this approval completes the request, the policy gate's checks run
  again first (`Healer.Healing.Policy.recheck/2`): it is refused with
  `{:policy, why}` when the patient is frozen, is past its budget, or its
  verdict is no longer degraded, and nothing is recorded. Otherwise the
  treatment starts (`:ok`). When more approvals are needed: `{:waiting, n}`.

  When the patient has another treatment in flight that holds this one off
  (one run by the patient's own app doesn't hold off another executor's,
  see the moduledoc), the approval is recorded and queued (`:queued`): the
  treatment starts once the executor is free, after the gate's checks again
  ("Queued approvals" in the moduledoc). Past the queue's bound
  (`Healer.Approvals.max_queued/0`): `{:error, :queue_full}`, and nothing
  is recorded.
  """
  @spec approve(Ecto.UUID.t(), keyword()) ::
          :ok | :queued | {:waiting, pos_integer()} | {:error, term()}
  def approve(id, opts \\ []) do
    case GenServer.call(__MODULE__, {:iex, :approve, id, opts}) do
      {:ok, %{state: "approved"}} -> :ok
      {:ok, %{state: "queued"}} -> :queued
      {:ok, %{state: "pending", remaining: n}} -> {:waiting, n}
      other -> other
    end
  end

  @doc """
  Denies a treatment waiting for people, from the healer's shell, as the
  named approver `by:` (any role for the patient), with a `reason:`. The
  request ends and the treatment never runs.
  """
  @spec deny(Ecto.UUID.t(), keyword()) :: :ok | {:error, term()}
  def deny(id, opts) do
    case GenServer.call(__MODULE__, {:iex, :deny, id, opts}) do
      {:ok, %{state: "denied"}} -> :ok
      other -> other
    end
  end

  @doc """
  Applies a verified answer from a channel (`Healer.Approvals.Channel`):
  `{:ok, %{state: state, remaining: n}}` or `{:error, why}`.
  """
  @spec decide(Healer.Approvals.Channel.answer()) :: {:ok, map()} | {:error, term()}
  def decide(answer), do: GenServer.call(__MODULE__, {:decide, answer})

  @doc """
  Turns the healer's kill switch on or off (every patient drops to
  `observe`). While it is on, a final approval starts nothing
  (`{:policy, :kill_switch}`), and a treatment in flight sends no further
  step: it rolls back what it applied.

  It is set here, in the caller, not through the healer's queue, so it
  applies at once whatever the healer is busy with. It is kept in the
  intent log and restored at boot (on if `HEALS_KILL_SWITCH=1` too, or if
  the log can't be read). Turning it on never waits for the log: if the
  entry can't be written the switch is on anyway, until a restart, and
  this returns `{:error, :not_recorded}`. Turning it off is written first;
  if that fails it stays on.
  """
  @spec kill_switch(boolean(), keyword()) :: :ok | {:error, :invalid_by | :not_recorded}
  def kill_switch(on?, opts) when is_boolean(on?) do
    case who(opts[:by]) do
      nil ->
        {:error, :invalid_by}

      by ->
        channel = LogText.cap(opts[:channel] || "iex", 64)

        :global.trans(
          {{__MODULE__, :kill_switch}, self()},
          fn -> set_kill_switch(on?, by, channel) end,
          [
            node()
          ]
        )
    end
  end

  defp set_kill_switch(true, by, channel) do
    put_kill_switch(true)
    Logger.warning("healer: kill switch on, by #{LogText.quoted(by)}")
    result = log_kill_switch(true, by, channel)
    # Every grant ends with it: switched off again, people are asked again.
    n = Grants.revoke_all(by)
    if n > 0, do: Logger.warning("healer: kill switch revoked #{n} grants")
    result
  end

  defp set_kill_switch(false, by, channel) do
    with :ok <- log_kill_switch(false, by, channel) do
      put_kill_switch(false)
      Logger.warning("healer: kill switch off, by #{LogText.quoted(by)}")
      :ok
    end
  end

  defp log_kill_switch(on?, by, channel) do
    case IntentLog.append(nil, "kill_switch", %{on: on?, by: by, channel: channel}) do
      {:ok, _} -> :ok
      _ -> not_recorded()
    end
  catch
    :exit, _ -> not_recorded()
  end

  defp not_recorded do
    Logger.error("healer: the kill switch change could not be written to the intent log")
    {:error, :not_recorded}
  end

  defp put_kill_switch(on?) do
    healing = Application.fetch_env!(:healer, :healing)
    Application.put_env(:healer, :healing, Keyword.put(healing, :kill_switch, on?))
  end

  # At boot: the configured switch, or the last one set at run time (its log
  # entry must hold, with the chain after it, and say on or off); on if that
  # can't be read or trusted (IntentLog.last/1).
  defp restore_kill_switch do
    stored =
      case IntentLog.last("kill_switch") do
        {:ok, nil} -> false
        {:ok, %{data: %{"on" => on?}}} when is_boolean(on?) -> on?
        {:ok, entry} -> {:unreadable, {:no_on_off, entry.seq}}
        {:error, why} -> {:unreadable, why}
      end

    case stored do
      {:unreadable, why} ->
        Logger.error("healer: kill switch state unreadable (#{inspect(why)}); it stays on")
        put_kill_switch(true)

      true ->
        Logger.warning("healer: kill switch restored: on")
        put_kill_switch(true)

      false ->
        :ok
    end
  end

  @doc """
  Waits until no incident is being considered or waits to be (tests, and
  the shell).
  """
  @spec sync() :: :ok
  def sync, do: GenServer.call(__MODULE__, :sync, 60_000)

  @max_steps 8
  @max_params_bytes Healer.Healing.Runbooks.max_params_bytes()
  @who_bytes 64

  @doc """
  A human proposes a treatment for an open incident: `steps` as a runbook
  gives them (`%{remedy: "name", params: %{}}`, at most #{@max_steps}, params
  at most #{@max_params_bytes} bytes of JSON each), `by:` who proposes it
  (required), and optionally `executor:` and `senders:` as in a runbook
  (default: the patient's own probe, and its signals only).

  The policy gate decides as for a runbook's treatment, except that it never
  runs on its own: an `:auto` decision becomes `:approve` (`operator_proposed`),
  so it waits for `approve/2`. Kept after approval, it becomes a runbook
  candidate (`Healer.Learning`). Phase 3's Planner proposes through here too,
  with `origin: "agent"` (`HealAgents.Runner`): the gate turns its `:auto`
  into `:approve` (`agent_proposed`), and no grant covers it.
  """
  @spec propose(Ecto.UUID.t(), [map()], keyword()) ::
          {:ok, Treatment.t()}
          | {:error, :not_found | :incident_closed | :busy | :invalid_steps | :invalid_by}
          | {:error, :invalid_executor | :not_recorded}
  def propose(incident_id, steps, opts),
    do: GenServer.call(__MODULE__, {:propose, incident_id, steps, opts})

  # Who did something, as recorded: a short, clean string.
  defp who(by) when is_binary(by) and by != "", do: LogText.cap(by, @who_bytes)
  defp who(_by), do: nil

  @doc "A patient's treatments, newest first."
  @spec treatments(String.t()) :: [Treatment.t()]
  def treatments(patient),
    do:
      Repo.all(from t in Treatment, where: t.patient == ^patient, order_by: [desc: t.inserted_at])

  # The reason column is varchar(255), counted in characters: a cap in bytes
  # fits it. A reason can carry a probe's detail ("step 0 failed:..."), and a
  # longer one would make the update raise mid-treatment.
  @reason_bytes 255

  @finished ~w(kept rolled_back rollback_failed interrupted)

  @doc false
  def set_state!(%Treatment{} = t, state, reason \\ nil) do
    changes =
      if reason,
        do: %{state: state, reason: LogText.cap(reason, @reason_bytes)},
        else: %{state: state}

    # Budgets and the cooldown count a treatment from its approval.
    changes =
      if state == "approved" and is_nil(t.started_at),
        do: Map.put(changes, :started_at, DateTime.utc_now()),
        else: changes

    t = t |> Ecto.Changeset.change(changes) |> Repo.update!()

    cond do
      state in @finished ->
        Grants.finished(t)
        :telemetry.execute([:healer, :treatment, :finished], %{}, %{treatment: t})

      # Ended without running: the incident's report may have waited for it.
      state in @unrun ->
        :telemetry.execute([:healer, :treatment, :ended], %{}, %{treatment: t})

      true ->
        :ok
    end

    t
  end

  @doc """
  Binds a treatment that is running to another session of its probe: a
  result its probe sent again after a reconnect (protocol 1.4) came on
  `to`. Written to the intent log before it takes effect.
  """
  @spec rebind_running!(Treatment.t(), String.t(), String.t()) :: Treatment.t()
  def rebind_running!(%Treatment{} = t, to, reason) do
    {:ok, _} = IntentLog.append(t.id, "rebound", %{from: t.session_id, to: to, reason: reason})
    t |> Ecto.Changeset.change(session_id: to) |> Repo.update!()
  end

  @doc false
  def update_step!(%Treatment{} = t, index, changes) do
    steps = List.update_at(t.steps, index, &Map.merge(&1, changes))
    t |> Ecto.Changeset.change(steps: steps) |> Repo.update!()
  end

  @pending Healer.Healing.Pending

  @impl true
  def init(:ok) do
    # Entries left by a previous run of this process lost their messages.
    :ets.delete_all_objects(@pending)
    restore_kill_switch()
    interrupt_leftovers()
    # One handler, whatever the number of restarts: a handler left by a dead
    # process would take an incident's pending slot and cast into the void.
    :telemetry.detach({__MODULE__, :incidents})

    :telemetry.attach_many(
      {__MODULE__, :incidents},
      @events,
      &__MODULE__.handle_event/4,
      __MODULE__
    )

    # A treatment that finishes frees its executor for a queued approval.
    :telemetry.detach({__MODULE__, :finished})

    :telemetry.attach(
      {__MODULE__, :finished},
      [:healer, :treatment, :finished],
      &__MODULE__.handle_finished/4,
      __MODULE__
    )

    {:ok,
     schedule_sweep(%{
       sweep: nil,
       tasks: %{},
       waiting: %{},
       order: :queue.new(),
       syncs: []
     })}
  end

  # Coalescing: each signal updates its incident, but the healer only needs
  # the latest state of each. The newest incident waits in @pending, and only
  # the first update while none is waiting sends a message, so a flood of
  # signals queues at most one message per open incident.
  @doc false
  def handle_event(_event, _measurements, %{incident: incident}, server) do
    if Application.fetch_env!(:healer, :healing)[:enabled], do: coalesce(incident, server)
  rescue
    ArgumentError -> :ok
  end

  # An entry is either inserted with a message for it, or updated in place
  # while it still waits. The healer may take the entry between the two
  # (`between` lets a test put that there): the update then finds nothing and
  # this goes round again, so no entry is ever left without a message.
  @doc false
  def coalesce(incident, server, between \\ fn -> :ok end) do
    cond do
      :ets.insert_new(@pending, {incident.id, incident}) ->
        GenServer.cast(server, {:incident_id, incident.id})

      between.() == :ok and :ets.update_element(@pending, incident.id, {2, incident}) ->
        :ok

      true ->
        coalesce(incident, server)
    end
  end

  @doc false
  def handle_finished(_event, _measurements, %{treatment: %Treatment{patient: patient}}, server),
    do: GenServer.cast(server, {:drain, patient})

  def handle_finished(_event, _measurements, _meta, _server), do: :ok

  @doc false
  @spec pending() :: non_neg_integer()
  def pending, do: :ets.info(@pending, :size)

  @impl true
  def handle_cast({:incident_id, id}, s) do
    case :ets.take(@pending, id) do
      [{^id, incident}] -> handle_cast({:incident, incident}, s)
      [] -> {:noreply, s}
    end
  end

  def handle_cast({:incident, %Incident{status: "open"} = incident}, s),
    do: {:noreply, s |> enqueue(incident) |> pump()}

  def handle_cast({:incident, _closed}, s), do: {:noreply, s}

  def handle_cast({:drain, patient}, s) do
    guarded("could not start a queued approval", fn -> drain(patient) end)
    {:noreply, s}
  end

  # Incidents waiting to be considered: the newest state of each, in the
  # order they first came.
  defp enqueue(s, incident) do
    order =
      if Map.has_key?(s.waiting, incident.id),
        do: s.order,
        else: :queue.in(incident.id, s.order)

    %{s | waiting: Map.put(s.waiting, incident.id, incident), order: order}
  end

  # Starts considering waiting incidents, within max_considering and one per
  # patient; a patient already being considered keeps its place.
  defp pump(s) do
    if map_size(s.tasks) >= (cfg(:max_considering) || 4),
      do: done?(s),
      else: next(s, :queue.to_list(s.order), [])
  end

  defp next(s, [], skipped), do: done?(%{s | order: :queue.from_list(Enum.reverse(skipped))})

  defp next(s, [id | rest], skipped) do
    incident = s.waiting[id]
    busy = s.tasks |> Map.values() |> Enum.any?(&(&1 == incident.patient))

    cond do
      busy ->
        next(s, rest, [id | skipped])

      map_size(s.tasks) >= (cfg(:max_considering) || 4) ->
        next(s, [], Enum.reverse(rest, [id | skipped]))

      true ->
        task = Task.Supervisor.async_nolink(Healer.Healing.Tasks, fn -> evaluate(incident) end)

        s = %{
          s
          | tasks: Map.put(s.tasks, task.ref, incident.patient),
            waiting: Map.delete(s.waiting, id)
        }

        next(s, rest, skipped)
    end
  end

  # Replies to sync/0 callers once nothing is left to consider.
  defp done?(%{syncs: syncs} = s) when syncs != [] do
    if map_size(s.tasks) == 0 and map_size(s.waiting) == 0 do
      Enum.each(syncs, &GenServer.reply(&1, :ok))
      %{s | syncs: []}
    else
      s
    end
  end

  defp done?(s), do: s

  # The approvals sweep. One timer at most: a sweep run by hand (`:sweep`)
  # replaces the pending one, and a timer message whose ref is not the
  # current one (cancelled, or from before a config change) is ignored, so
  # turning `sweep_ms` off stops the sweeps for good.
  @impl true
  def handle_info({ref, result}, %{tasks: tasks} = s) when is_map_key(tasks, ref) do
    Process.demonitor(ref, [:flush])
    s = %{s | tasks: Map.delete(tasks, ref)}

    with {:propose, incident, plan} <- result do
      guarded("could not record a proposal for #{incident.id}", fn -> commit(incident, plan) end)
    end

    {:noreply, pump(s)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{tasks: tasks} = s)
      when is_map_key(tasks, ref) do
    Logger.error("healer: considering an incident failed: #{LogText.quoted(inspect(reason))}")
    {:noreply, pump(%{s | tasks: Map.delete(tasks, ref)})}
  end

  def handle_info(:sweep, s), do: {:noreply, sweep(s)}
  def handle_info({:sweep, tag}, %{sweep: {tag, _timer}} = s), do: {:noreply, sweep(s)}
  def handle_info({:sweep, _stale}, s), do: {:noreply, s}

  defp sweep(s) do
    safely(&Approvals.sweep/0)
    safely(&Grants.sweep/0)
    guarded("could not start a queued approval", fn -> drain(:all) end)
    schedule_sweep(s)
  end

  defp schedule_sweep(s) do
    with {_tag, timer} <- s.sweep, do: Process.cancel_timer(timer)

    case Application.get_env(:healer, :approvals, [])[:sweep_ms] do
      ms when is_integer(ms) and ms > 0 ->
        tag = make_ref()
        %{s | sweep: {tag, Process.send_after(self(), {:sweep, tag}, ms)}}

      _ ->
        %{s | sweep: nil}
    end
  end

  # An answer that can't be recorded is the caller's error, never a crash of
  # this process (a restart would interrupt every treatment in flight).
  # A query that exits (its connection lost, the pool gone) is the same: a
  # sweep that fails is logged and the next one runs as usual.
  defp safely(fun) do
    fun.()
  rescue
    e ->
      Logger.error("healer: approvals: #{LogText.quoted(Exception.message(e))}")
      {:error, :not_recorded}
  catch
    :exit, reason ->
      Logger.error("healer: approvals: #{LogText.quoted(Exception.format_exit(reason))}")
      {:error, :not_recorded}
  end

  # Work that must never crash this process (a restart would interrupt every
  # treatment in flight): an error or an exit (a call that timed out, the
  # pool gone) is logged.
  defp guarded(what, fun) do
    fun.()
  rescue
    e -> Logger.error("healer: #{what}: #{LogText.quoted(Exception.message(e))}")
  catch
    :exit, reason ->
      Logger.error("healer: #{what}: #{LogText.quoted(Exception.format_exit(reason))}")
  end

  defp iex_answer(decision, id, opts) do
    with {:ok, by} <- by(opts[:by]),
         {:ok, t} <- waiting(id),
         {:ok, r} <- Approvals.ensure(t),
         {:ok, answer} <-
           Channel.IEx.verify(%{
             by: by,
             request_id: r.id,
             decision: decision,
             reason: opts[:reason],
             steps_hash: opts[:steps_hash]
           }) do
      decide(r, t, answer)
    end
  end

  defp waiting(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        case Repo.get(Treatment, id) do
          nil -> {:error, :not_found}
          %Treatment{state: state} = t when state in @waiting -> {:ok, t}
          %Treatment{state: state} -> {:error, {:not_awaiting, state}}
        end

      :error ->
        {:error, :not_found}
    end
  end

  # One answer, by the rules of Healer.Approvals. The approval that completes
  # a request starts the treatment, after the policy gate's checks again; if
  # they refuse, nothing is recorded and the request stays pending.
  defp decide(r, t, answer) do
    case Approvals.check(r, t, answer) do
      :ok ->
        apply_answer(r, t, answer)

      :expired ->
        Approvals.expire(r, t)
        {:error, :expired}

      {:void, why} ->
        Approvals.void(r, t, why)
        {:error, :void}

      {:error, why} = error ->
        Logger.warning(
          "healer: answer to #{LogText.quoted(r.id)} by #{LogText.quoted(answer.approver.id)} " <>
            "refused: #{LogText.quoted(why)}"
        )

        error
    end
  end

  defp apply_answer(r, t, %{decision: :deny} = answer), do: Approvals.record_denial(r, t, answer)

  defp apply_answer(r, t, answer) do
    remaining = Approvals.remaining(r)

    cond do
      remaining > 1 ->
        Approvals.record_approval(r, answer)

      # Complete and queued already: it starts when the executor is free.
      remaining == 0 and Approvals.queued?(r) ->
        {:ok, %{state: "queued", remaining: 0}}

      true ->
        final(r, t, answer)
    end
  end

  defp final(r, t, answer) do
    with {:ok, t} <- rebind(t),
         :ok <- recheck(t) do
      {:ok, result} = Approvals.record_final(r, answer)
      t = set_state!(t, "approved")
      start(t)
      {:ok, result}
    else
      :error ->
        {:error, :probe_changed}

      # Another treatment holds the executor: the approval waits for it.
      {:deny, :busy} ->
        Approvals.record_queued(r, answer)

      {:deny, why} ->
        refused(r, t, answer.approver.id, to_string(why))
        {:error, {:policy, why}}
    end
  end

  # Queued approvals of the patient (or every patient's, `:all`), in the
  # order they were queued: each starts if it may now (moduledoc, "Queued
  # approvals").
  defp drain(patient) do
    for {r, channel} <- Approvals.queued(patient),
        t = Repo.get(Treatment, r.treatment_id),
        do: start_queued(r, t, channel)

    :ok
  end

  defp start_queued(r, t, channel) do
    case Approvals.still_open(r, t) do
      :ok ->
        if Approvals.remaining(r) == 0, do: start_now(r, t, channel), else: :waiting

      :expired ->
        Approvals.expire(r, t)
        :expired

      {:void, why} ->
        Approvals.void(r, t, why)
        :void

      {:error, _not_pending} ->
        :gone
    end
  end

  defp start_now(r, t, channel) do
    with {:ok, t} <- rebind(t),
         :ok <- recheck(t) do
      {:ok, _} = Approvals.complete(r, channel)
      t |> set_state!("approved") |> start()
      :started
    else
      # The bound probe is gone: it waits for it, within the expiry.
      :error ->
        :waiting

      {:deny, :busy} ->
        :busy

      {:deny, why} ->
        Approvals.void(r, t, "gate refused at start: #{why}")
        :refused
    end
  end

  # A refused final approval is written once per request, approver and
  # reason: an approver who sends it again and again can't grow the
  # append-only log (or push later entries out of the report's view).
  defp refused(r, t, by, why) do
    data = %{request: r.id, reason: why, by: by}

    seen? =
      Repo.exists?(
        from e in IntentEntry,
          where:
            e.treatment_id == ^t.id and e.event == "approval_refused" and
              fragment("?->>'request'", e.data) == ^r.id and
              fragment("?->>'reason'", e.data) == ^why and fragment("?->>'by'", e.data) == ^by
      )

    if not seen?, do: {:ok, _} = IntentLog.append(t.id, "approval_refused", data)

    Throttle.warn({:healing_log, t.patient}, fn ->
      "healer: approval of #{LogText.quoted(t.id)} refused: #{LogText.quoted(why)}"
    end)
  end

  @impl true
  def handle_call({:iex, decision, id, opts}, _from, s) do
    {:reply, safely(fn -> iex_answer(decision, id, opts) end), s}
  end

  def handle_call({:decide, answer}, _from, s) do
    reply =
      safely(fn ->
        with %Request{} = r <- Approvals.get(answer.request_id) || {:error, :not_found},
             %Treatment{} = t <- Repo.get(Treatment, r.treatment_id) || {:error, :not_found} do
          decide(r, t, answer)
        end
      end)

    {:reply, reply, s}
  end

  def handle_call(:sync, from, s), do: {:noreply, done?(%{s | syncs: [from | s.syncs]})}

  # A proposal that can't be recorded is the caller's error, never a crash of
  # this process (a restart would interrupt every treatment in flight).
  def handle_call({:propose, incident_id, steps, opts}, _from, s) do
    {:reply, operator_proposal(incident_id, steps, opts), s}
  rescue
    e ->
      Logger.error("healer: proposal not recorded: #{LogText.quoted(Exception.message(e))}")
      {:reply, {:error, :not_recorded}, s}
  catch
    :exit, reason ->
      Logger.error(
        "healer: proposal not recorded: #{LogText.quoted(Exception.format_exit(reason))}"
      )

      {:reply, {:error, :not_recorded}, s}
  end

  # Who proposes through propose/3: a person, or an agent (Phase 3).
  defp proposer("agent"), do: "agent"
  defp proposer(_), do: "operator"

  defp operator_proposal(incident_id, steps, opts) do
    with {:ok, by} <- by(opts[:by]),
         {:ok, steps} <- operator_steps(steps),
         {:ok, executor, senders} <- scope(opts),
         {:ok, incident} <- open_incident(incident_id) do
      if in_flight?(incident.patient, executor) do
        {:error, :busy}
      else
        origin = proposer(opts[:origin])

        plan = %{
          name: "(#{origin})",
          reason: "proposed by #{by}",
          steps: steps,
          executor: executor,
          senders: senders,
          origin: origin,
          by: by,
          state: nil
        }

        {:ok, propose(incident, plan)}
      end
    end
  end

  defp by(by), do: if(who = who(by), do: {:ok, who}, else: {:error, :invalid_by})

  defp open_incident(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        case Repo.get(Incident, id) do
          nil -> {:error, :not_found}
          %Incident{status: "open"} = i -> {:ok, i}
          _ -> {:error, :incident_closed}
        end

      :error ->
        {:error, :not_found}
    end
  end

  # Steps as a runbook writes them, bounded.
  defp operator_steps(steps)
       when is_list(steps) and steps != [] and length(steps) <= @max_steps do
    steps
    |> Enum.map(&operator_step/1)
    |> then(&if(nil in &1, do: {:error, :invalid_steps}, else: {:ok, &1}))
  end

  defp operator_steps(_steps), do: {:error, :invalid_steps}

  defp operator_step(%{remedy: remedy} = step) when is_binary(remedy) or is_atom(remedy) do
    remedy = to_string(remedy)
    params = Map.get(step, :params, %{})

    with true <- remedy != "" and byte_size(remedy) <= @who_bytes and String.valid?(remedy),
         true <- is_map(params),
         {:ok, json} <- Jason.encode(params),
         true <- byte_size(json) <= @max_params_bytes do
      %{remedy: remedy, params: Jason.decode!(json)}
    else
      _ -> nil
    end
  end

  defp operator_step(_step), do: nil

  # executor: and senders: as a runbook gives them.
  defp scope(opts) do
    executor = Keyword.get(opts, :executor, :patient)
    senders = Keyword.get(opts, :senders, [executor])

    if principal?(executor) and is_list(senders) and senders != [] and
         Enum.all?(senders, &principal?/1),
       do: {:ok, executor, senders},
       else: {:error, :invalid_executor}
  end

  defp principal?(p) when p in [:patient, :probe, :ingest], do: true

  defp principal?(p) when is_binary(p),
    do: p != "" and byte_size(p) <= 255 and String.valid?(p) and String.contains?(p, ":")

  defp principal?(_p), do: false

  # Treatments a previous run of the healer left mid-flight: nobody knows what
  # state the probe is in, so they freeze the patient (`interrupted`).
  # At boot, a treatment still active was cut off by the healer stopping:
  # interrupted, and said so in its intent log (with the state it was in).
  defp interrupt_leftovers do
    cut = Repo.all(from(t in Treatment, where: t.state in @active, select: {t.id, t.state}))
    ids = Enum.map(cut, &elem(&1, 0))

    from(t in Treatment, where: t.id in ^ids and t.state in @active)
    |> Repo.update_all(set: [state: "interrupted", reason: "the healer stopped mid-treatment"])

    for {id, was} <- cut,
        do: IntentLog.append(id, "interrupted", %{was: was, reason: "healer_restarted"})

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  A treatment step's result that reached no executor, sent again by a 1.4
  probe after a reconnect (`Healer.ProbeLink.Session`): when the healer
  restarted mid-treatment, the treatment was interrupted and its executor is
  gone, but the probe still says what became of the step.

  It is recorded, never acted on: in the intent log (`result_after_restart`:
  step, outcome, undo ref, who reported it) and in the treatment's reason,
  so a person can see that a step was applied and roll it back. Only for an
  interrupted treatment of the probe's own patient, and only when the result
  names the session the treatment was bound to (a session id is given to
  that one connection alone); once per step.
  """
  @spec result_after_restart(V1.TreatmentResult.t(), String.t(), String.t() | nil) ::
          :recorded | :ignored
  def result_after_restart(%V1.TreatmentResult{} = r, patient, principal) do
    with {:ok, id} <- Ecto.UUID.cast(r.treatment_id),
         %Treatment{state: "interrupted", patient: ^patient, session_id: sid} = t
         when is_binary(sid) and sid == r.session_id <- Repo.get(Treatment, id),
         false <- reported?(id, r.step_index) do
      outcome =
        r.outcome |> to_string() |> String.replace_prefix("OUTCOME_", "") |> String.downcase()

      {:ok, _} =
        IntentLog.append(id, "result_after_restart", %{
          step: r.step_index,
          outcome: outcome,
          undo_ref: LogText.cap(r.undo_ref, 128),
          detail: LogText.cap(r.detail, 255),
          reported_by: principal
        })

      reason =
        "the healer stopped mid-treatment; after it restarted the probe reported step " <>
          "#{r.step_index} #{outcome}" <>
          if(outcome == "applied",
            do: ": it was not verified, check it and roll it back if needed",
            else: ""
          )

      t |> Ecto.Changeset.change(reason: LogText.cap(reason, 255)) |> Repo.update!()

      Logger.warning(
        "heals: treatment #{t.id} (#{patient}): a result came after the healer restarted: " <>
          "step #{r.step_index} #{outcome}"
      )

      :recorded
    else
      _ -> :ignored
    end
  rescue
    _ -> :ignored
  end

  defp reported?(id, step) do
    id
    |> IntentLog.for_treatment()
    |> Enum.any?(&(&1.event == "result_after_restart" and &1.data["step"] == step))
  end

  # In a task (Healer.Healing.Tasks): the heavy part of considering an
  # incident, outside this process. What it finds is recorded by commit/2.
  @doc false
  def evaluate(incident) do
    # A security incident freezes its patient for auto-heal, whether or not
    # a runbook treats it (Healer.Healing.Security).
    Security.freeze(incident)

    with false <- busy?(incident, nil),
         {:ok, plan} <- Runbooks.match(incident, senders(incident), free_runbooks(incident)),
         plan = Map.put(plan, :principal, charged(incident, plan)),
         false <- busy?(incident, plan.executor),
         false <- over_proposals?(incident.patient, plan.executor, plan.principal) do
      verdict = gate_verdict(incident.patient, plan.senders, plan.executor)
      {:propose, incident, Map.merge(plan, %{verdict: verdict, advice: advice(incident)})}
    else
      _ -> :skip
    end
  end

  # In this process: the cheap checks again (another proposal may have been
  # recorded meanwhile), and a learned runbook's state read again from the
  # database, not the runbook cache (retired or demoted while the task
  # evaluated: gone, or held to its new state), then the proposal.
  @doc false
  def commit(incident, plan) do
    with {:ok, plan} <- current(plan),
         false <- busy?(incident, plan.executor),
         false <- over_proposals?(incident.patient, plan.executor, plan[:principal]) do
      propose(incident, plan)
    else
      _ -> nil
    end
  end

  defp current(%{state: state, name: name} = plan) when is_binary(state) do
    # A config runbook of that name wins it (Runbooks.all/0).
    config = Enum.find(Application.get_env(:healer, :runbooks, []), &(&1.name == name))
    state = if config, do: config[:state], else: Learning.Library.state(name)
    if state, do: {:ok, %{plan | state: state}}, else: :gone
  end

  defp current(plan), do: {:ok, plan}

  # The sender a runbook's proposal is charged to: one the runbook allows
  # whose signals are in the incident and that still has room for a
  # proposal, as for its approval request (Healer.Approvals.charged/3).
  defp charged(incident, plan) do
    counts = proposal_counts(incident.patient, plan.executor)
    max = Map.get(cfg(:limits), :proposals_per_patient, 20)

    Healer.Approvals.charged(
      %Treatment{
        patient: incident.patient,
        senders: Enum.map(plan.senders, &Runbooks.dump_executor/1)
      },
      incident,
      &(Healer.FairShare.admit?(counts, max, &1) and principal_room?(incident.patient, &1))
    )
  end

  # Proposals for the patient by this executor in the budget window, denied
  # ones included: past limits.proposals_per_patient its incidents are
  # skipped (logged within the patient's log budget). Per executor, like the
  # treatment budget and the freeze (context/3): a patient's own app can't use
  # up what the operator probe needs to act on it. And shared fairly between
  # the senders charged (fair share past the cap, Healer.FairShare): one
  # sender's flood of distinct incidents can't use up the room of another
  # sender's runbooks for the same executor (up to twice the cap in all).
  defp over_proposals?(patient, executor, principal) do
    max = Map.get(cfg(:limits), :proposals_per_patient, 20)
    over? = not Healer.FairShare.admit?(proposal_counts(patient, executor), max, principal)

    if over?,
      do:
        Throttle.warn({:healing_log, patient}, fn ->
          "healer: #{LogText.quoted(patient)} had #{max} proposals in the budget window; incident skipped"
        end)

    over? or over_principal?(patient, principal)
  end

  # Proposals charged to the sender in the budget window, for all its
  # patients and executors: past limits.proposals_per_principal, shared
  # fairly between its patients (Healer.FairShare), so patient names it
  # made up share one room. Logged within the sender's log budget, not a
  # patient's (made-up names would each have one).
  defp over_principal?(patient, principal) do
    over? = not principal_room?(patient, principal)

    if over?,
      do:
        Throttle.warn({:healing_log, {:principal, principal}}, fn ->
          "healer: #{LogText.quoted(principal)} was charged #{principal_max()} proposals in the budget window; incident of #{LogText.quoted(patient)} skipped"
        end)

    over?
  end

  defp principal_room?(_patient, nil), do: true

  defp principal_room?(patient, principal) do
    principal == Health.contract_sender() or
      Healer.FairShare.admit?(principal_proposal_counts(principal), principal_max(), patient)
  end

  defp principal_max, do: Map.get(cfg(:limits), :proposals_per_principal, 100)

  # Proposals charged to the principal in the budget window, per patient.
  defp principal_proposal_counts(principal) do
    since = DateTime.add(DateTime.utc_now(), -cfg(:limits).window_ms, :millisecond)

    Repo.all(
      from t in Treatment,
        where: t.principal == ^principal and t.inserted_at > ^since,
        group_by: t.patient,
        select: {t.patient, count()}
    )
    |> Map.new()
  end

  # Proposals for the patient by the executor in the budget window, per
  # sender charged.
  defp proposal_counts(patient, executor) do
    since = DateTime.add(DateTime.utc_now(), -cfg(:limits).window_ms, :millisecond)
    executor = Runbooks.dump_executor(executor)

    Repo.all(
      from t in Treatment,
        where:
          t.patient == ^patient and fragment("coalesce(?, 'patient')", t.executor) == ^executor and
            t.inserted_at > ^since,
        group_by: t.principal,
        select: {t.principal, count()}
    )
    |> Map.new()
  end

  # The gate's verdict for a treatment whose runbook trusts `senders` (and its
  # executor): their readings only, as verification counts them
  # (Executor), so a principal the runbook leaves out can neither hide a
  # breach by reporting healthy readings nor make one up.
  defp gate_verdict(patient, senders, executor) do
    verifiers =
      Runbooks.verifiers(
        Enum.map(senders || [], &Runbooks.dump_executor/1),
        executor && Runbooks.dump_executor(executor)
      )

    Health.verdict(patient, senders: verifiers)
  end

  # Whether the incident must wait: a treatment of the patient in flight
  # that holds off the executor (in_flight?/2; `executor` nil: one that
  # holds off every executor), or (`executor` given) one of the incident by
  # that executor waiting for people or in the cooldown. Waiting and the
  # cooldown are per executor, like the flapping budget: treatments by the
  # patient's own app, even one it holds waiting for approval or running,
  # can't hold off the operator probe's.
  defp busy?(incident, executor) do
    cooldown = DateTime.add(DateTime.utc_now(), -cfg(:cooldown_ms), :millisecond)

    in_flight?(incident.patient, executor) or
      Repo.exists?(from t in Treatment, where: ^held(incident, executor, cooldown))
  end

  # Whether a treatment of the patient in flight (other than `except`) holds
  # off one by `executor` (nil: holds off any executor). One run by the
  # patient's own app holds off only the app's own (moduledoc, "In flight").
  defp in_flight?(patient, executor, except \\ nil) do
    own_only? = executor != nil and Runbooks.dump_executor(executor) != "patient"

    from(t in Treatment, where: t.patient == ^patient and t.state in @active)
    |> then(&if(except, do: where(&1, [t], t.id != ^except), else: &1))
    |> then(fn q ->
      if executor == nil or own_only?,
        do: where(q, [t], fragment("coalesce(?, 'patient')", t.executor) != "patient"),
        else: q
    end)
    |> Repo.exists?()
  end

  defp held(_incident, nil, _cooldown), do: dynamic([_t], false)

  defp held(incident, executor, cooldown) do
    executor = Runbooks.dump_executor(executor)

    dynamic(
      [t],
      fragment("coalesce(?, 'patient')", t.executor) == ^executor and ^held(incident, cooldown)
    )
  end

  # A treatment of the incident waiting for people or in the cooldown.
  defp held(incident, cooldown) do
    dynamic(
      [t],
      t.incident_id == ^incident.id and
        (t.state in @waiting or
           fragment("coalesce(?, ?)", t.started_at, t.inserted_at) > ^cooldown or
           (t.state in @unrun and t.updated_at > ^cooldown))
    )
  end

  # The runbooks whose executor holds no treatment of the incident (waiting
  # or cooling down), nor (the patient's own app) a treatment of the patient
  # in flight: the first of the others that matches is considered, so one
  # executor's runbook listed first can't keep another's from it.
  defp free_runbooks(incident) do
    cooldown = DateTime.add(DateTime.utc_now(), -cfg(:cooldown_ms), :millisecond)

    held =
      from(t in Treatment,
        where: ^held(incident, cooldown),
        or_where: t.patient == ^incident.patient and t.state in @active,
        select: fragment("coalesce(?, 'patient')", t.executor),
        distinct: true
      )
      |> Repo.all()

    Enum.reject(Runbooks.all(), &(Runbooks.dump_executor(Runbooks.executor(&1)) in held))
  end

  # The principals that sent the incident's signals in the health window.
  defp senders(incident) do
    since = DateTime.add(DateTime.utc_now(), -cfg(:window_ms), :millisecond)

    Repo.all(
      from e in SignalEvent,
        where: e.incident_id == ^incident.id and e.received_at > ^since,
        distinct: true,
        select: e.sender
    )
  end

  defp propose(incident, plan) do
    steps = Enum.map(plan.steps, &%{remedy: &1.remedy, params: &1.params})
    session = bind(incident.patient, plan.executor, Enum.map(steps, & &1.remedy))
    descriptors = descriptors(session)

    {security?, steps, evidence} = secure_steps(incident, steps, descriptors)

    case security? && same_response(incident.patient, steps) do
      %Treatment{} = t -> corroborate(t, incident, plan)
      _ -> propose(incident, plan, {steps, session, descriptors}, {security?, evidence})
    end
  end

  # A security response with the same steps (remedies and targets) already
  # waiting or running for the patient: two detectors saw the same thing
  # (seen on a pilot: Falco and Tetragon, one shell, two requests for the
  # same pod). The second incident is recorded on the first treatment; the
  # approvers get one request.
  @corroborates ~w(awaiting_approval approved applying verifying)
  defp same_response(patient, steps) do
    want = Enum.map(steps, &step_key/1)

    from(t in Treatment,
      where: t.patient == ^patient and t.security == true and t.state in @corroborates,
      order_by: [desc: t.inserted_at],
      limit: 20
    )
    |> Repo.all()
    |> Enum.find(fn t -> Enum.map(t.steps, &step_key/1) == want end)
  end

  defp step_key(st) do
    remedy = st[:remedy] || st["remedy"]
    params = st[:params] || st["params"] || %{}
    {to_string(remedy), params |> Jason.encode!() |> Jason.decode!()}
  end

  defp corroborate(t, incident, plan) do
    _ =
      append(t.id, "corroborated", %{
        incident: incident.id,
        runbook: plan.name,
        kind: incident.kind,
        source: incident.source
      })

    nil
  end

  defp propose(incident, plan, {steps, session, descriptors}, {security?, evidence}) do
    known = Enum.map(steps, &descriptors[&1.remedy]) |> Enum.reject(&is_nil/1)

    ctx = context(incident, descriptors, Map.put(plan, :security?, security?))

    {decision, why} =
      steps
      |> Policy.decide(ctx)
      |> Policy.tighten(%{
        origin: plan[:origin] || "runbook",
        state: plan[:state],
        level: Policy.level(known),
        reversible?: Enum.all?(known, &(&1.reversibility != :forward_only))
      })
      |> Policy.secure(%{
        security?: security?,
        frozen?: security? or Security.frozen?(incident.patient)
      })

    stored = stored_steps(steps, descriptors)

    dry? = dry_run?(incident.patient)

    {decision, why, grant} =
      maybe_granted(dry?, {decision, why}, %{
        patient: incident.patient,
        incident: incident,
        executor: Runbooks.dump_executor(plan.executor),
        level: Policy.level(known),
        steps: stored,
        origin: plan[:origin] || "runbook"
      })

    advice = Map.get_lazy(plan, :advice, fn -> advice(incident) end)

    # Void until its proposed entry is written: a failed append leaves
    # nothing in flight.
    t =
      Repo.insert!(%Treatment{
        patient: incident.patient,
        incident_id: incident.id,
        fingerprint: incident.fingerprint,
        runbook: plan.name,
        executor: Runbooks.dump_executor(plan.executor),
        senders: Enum.map(plan.senders, &Runbooks.dump_executor/1),
        principal: plan[:principal],
        namespace: plan[:namespace],
        level: Policy.level(known),
        steps: stored,
        security: security?,
        grant_id: grant_id(grant),
        state: "void",
        session_id: session && session[:session_id],
        decision: Atom.to_string(decision),
        reason: LogText.cap("#{plan.reason} (#{why})", @reason_bytes),
        origin: plan[:origin] || "runbook",
        proposed_by: plan[:by],
        advice: advice
      })

    proposed =
      append(t.id, "proposed", %{
        incident: incident.id,
        runbook: plan.name,
        decision: decision,
        why: why,
        session: t.session_id,
        steps: t.steps,
        origin: t.origin,
        by: t.proposed_by,
        advice: advice,
        security: security?,
        evidence: evidence,
        grant: grant_entry(grant),
        heal_mode: heal_mode(dry?)
      })

    case proposed do
      :ok ->
        recorded(dry?, t, incident, plan, {decision, why}, advice, {descriptors, ctx.verdict})

      :error ->
        Logger.error(
          "healer: #{LogText.quoted(incident.patient)} #{LogText.quoted(plan.name)}: " <>
            "the intent log refused the proposal; it is void"
        )

        set_state!(t, "void", "intent_log_unavailable")
    end
  end

  # Heal mode dry_run (docs/22, M3): for a patient matching a
  # `heal_modes` entry (config :healing, `%{"glob" => "dry_run"}`), a
  # treatment is planned and gated as usual and then recorded as what would
  # have happened: who would have let it run (the gate alone, or people:
  # how many), and each step checked against what the bound probe offers.
  # Nothing is sent, nobody is asked, no grant is used, no budget counted.
  defp dry_run?(patient) do
    Enum.any?(cfg(:heal_modes) || %{}, fn {scope, mode} ->
      to_string(mode) == "dry_run" and Approvers.scope_matches?(scope, patient)
    end)
  end

  # Once the proposal is in the intent log: a dry run (unless refused), or
  # on its way (run, people asked, or refused).
  defp recorded(true, t, _incident, _plan, {decision, why}, _advice, {descriptors, _verdict})
       when decision != :deny,
       do: dry_run(t, {decision, why}, descriptors)

  defp recorded(_dry?, t, incident, plan, {decision, why}, advice, gate) do
    t = set_state!(t, state_for(decision))
    proposed(t, incident, plan, {decision, why}, advice, gate)
  end

  defp heal_mode(true), do: "dry_run"
  defp heal_mode(false), do: "in_place"

  # A dry run asks no grant: nothing will run.
  defp maybe_granted(true, {decision, why}, _plan), do: {decision, why, nil}
  defp maybe_granted(false, decision, plan), do: granted(decision, plan)

  defp dry_run(t, {decision, why}, descriptors) do
    checks =
      Enum.map(t.steps, fn st ->
        d = descriptors[st["remedy"]]

        %{
          remedy: st["remedy"],
          offered: d != nil,
          level: d && d.level,
          reversibility: d && Atom.to_string(d.reversibility),
          params: is_map(st["params"])
        }
      end)

    reversible? = Enum.all?(t.steps, &(&1["reversibility"] != "forward_only"))

    would =
      case decision do
        :auto ->
          "run without asking"

        :approve ->
          "ask #{elem(Approvals.requirement(t.patient, t.level || 0, reversible?), 0)} approver(s)"

        :suggest ->
          "suggest it to people"
      end

    ok? = Enum.all?(checks, &(&1.offered and &1.params))

    _ =
      append(t.id, "dry_run", %{
        decision: decision,
        why: why,
        would: would,
        checks: checks,
        valid: ok?
      })

    Logger.info(
      "healer: #{LogText.quoted(t.patient)} dry run: would #{would} (#{why}); nothing sent"
    )

    set_state!(
      t,
      "dry_run",
      "dry run: would #{would}#{if ok?, do: "", else: "; a step would be refused"}"
    )
  end

  # The steps as a treatment keeps them, with each one's reversibility.
  defp stored_steps(steps, descriptors) do
    Enum.map(steps, fn st ->
      d = descriptors[st.remedy]

      %{
        "remedy" => st.remedy,
        "params" => st.params,
        "reversibility" => d && Atom.to_string(d.reversibility)
      }
      |> then(&if(st[:added], do: Map.put(&1, "added", st.added), else: &1))
    end)
  end

  defp grant_id(nil), do: nil
  defp grant_id(g), do: g.id

  defp grant_entry(nil), do: nil

  defp grant_entry(g),
    do: %{
      id: g.id,
      kind: g.kind,
      signed_by: Enum.map(g.signed_by, & &1["id"]),
      heals: g.heals,
      max_heals: g.max_heals
    }

  # A grant answers only who lets a treatment run: a decision for people in
  # the patient's autonomy mode (Healer.Grants.grantable?/1), never a
  # refusal, a security treatment or an operator's proposal. A patient the
  # gate finds flapping is no longer covered by any grant.
  defp granted({:approve, why}, plan) do
    with true <- Grants.grantable?(why),
         {:ok, g} <- Grants.cover(plan) do
      {:auto, :grant, g}
    else
      _ -> {:approve, why, nil}
    end
  end

  defp granted({:deny, :flapping}, plan) do
    Grants.flapping(plan.patient)
    {:deny, :flapping, nil}
  end

  defp granted({d, why}, _plan), do: {d, why, nil}

  # A security incident: it freezes the patient, and its treatment captures
  # evidence first where the bound probe offers it (Healer.Healing.Evidence).
  defp secure_steps(incident, steps, descriptors) do
    if Security.freeze(incident) do
      {added, why} = Evidence.plan(steps, descriptors)
      {true, added ++ steps, why}
    else
      {false, steps, nil}
    end
  end

  # An intent log entry; :error if it can't be written, in time or at all.
  defp append(treatment_id, event, data) do
    case IntentLog.append(treatment_id, event, data) do
      {:ok, _} -> :ok
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  defp proposed(t, incident, plan, {decision, why}, advice, {descriptors, verdict}) do
    Logger.info(
      "healer: #{LogText.quoted(incident.patient)} #{LogText.quoted(plan.name)}: #{decision} (#{LogText.quoted(why)})"
    )

    if advice,
      do:
        Logger.info(
          "healer: #{LogText.quoted(incident.patient)} advice: #{LogText.quoted(advice)}"
        )

    case decision do
      :auto ->
        start(t)
        t

      d when d in [:approve, :suggest] ->
        request(t, incident, descriptors, verdict)

      _ ->
        t
    end
  end

  # People decide: open the approval request. Past the bound on pending
  # requests the treatment is denied, never left waiting unseen.
  defp request(t, incident, descriptors, verdict) do
    case Approvals.open(t, incident, descriptors, verdict) do
      {:ok, _r} ->
        t

      {:error, :full} ->
        Logger.warning(
          "healer: #{LogText.quoted(t.patient)}: too many pending approval requests; denied"
        )

        set_state!(t, "denied", "approval_queue_full")
    end
  end

  # Advisory only: a failure to find similar incidents never stops a proposal.
  defp advice(incident) do
    Learning.advice(incident)
  rescue
    e ->
      Logger.warning("healer: no advice: #{LogText.quoted(Exception.message(e))}")
      nil
  end

  defp state_for(:auto), do: "approved"
  defp state_for(:approve), do: "awaiting_approval"
  defp state_for(:suggest), do: "suggested"
  defp state_for(:deny), do: "denied"

  defp start(t),
    do: {:ok, _} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})

  # `scope` is the plan (or the treatment): whose readings the gate's
  # verdict trusts (gate_verdict/3), and the verdict if already evaluated.
  #
  # The freeze and the treatment budget are the patient's per executor
  # (`patient`, `probe`, or one probe): treatments a patient's own app makes
  # fail, or never answers, can't stop the operator probe from rolling it
  # back. The flapping budget is per problem (fingerprint) and executor, for
  # the same reason. A treatment stored without an executor is the
  # patient's (Runbooks.load_executor/1).
  defp context(incident, descriptors, scope) do
    limits = cfg(:limits)
    since = DateTime.add(DateTime.utc_now(), -limits.window_ms, :millisecond)
    # A treatment whose every step the probe refused at admission
    # (`rejected:*`) changed nothing: it counts toward neither budget (seen on
    # a pilot: rollbacks refused during an outage held off the right one
    # minutes later as flapping).
    acted = ~w(approved applying verifying kept rolling_back rolled_back rollback_failed)
    executor = Runbooks.dump_executor(scope.executor)

    %{
      mode: Map.get(cfg(:modes), incident.patient, cfg(:mode)),
      kill_switch?: cfg(:kill_switch),
      # A security incident's treatment doesn't wait for a degraded verdict
      # (Policy, rule 3).
      security?: Map.get(scope, :security?, false) == true,
      signer_ready?: Signer.ready?(),
      plaintext_link?: not TLS.acting?(Application.fetch_env!(:healer, :probe_link)),
      verdict:
        Map.get_lazy(scope, :verdict, fn ->
          gate_verdict(incident.patient, scope.senders, scope.executor)
        end),
      descriptors: descriptors,
      frozen?:
        Repo.exists?(
          from t in Treatment,
            where:
              t.patient == ^incident.patient and
                fragment("coalesce(?, 'patient')", t.executor) == ^executor and
                t.state in ["rollback_failed", "interrupted"]
        ),
      recent_for_patient:
        count(
          from t in Treatment,
            where:
              t.patient == ^incident.patient and
                fragment("coalesce(?, 'patient')", t.executor) == ^executor and t.state in ^acted and
                fragment("coalesce(?, ?)", t.started_at, t.inserted_at) > ^since and
                not (t.state == "rolled_back" and
                       fragment(
                         "EXISTS (SELECT 1 FROM unnest(?) s WHERE s->>'outcome' LIKE 'rejected%') AND NOT EXISTS (SELECT 1 FROM unnest(?) s WHERE s->>'outcome' IS NOT NULL AND s->>'outcome' NOT LIKE 'rejected%')",
                         t.steps,
                         t.steps
                       ))
        ),
      recent_for_fingerprint:
        recent_for_fingerprint(incident.patient, {incident.fingerprint, executor}, acted, since),
      limits: limits
    }
  end

  defp count(query), do: Repo.aggregate(query, :count)

  # A treatment recorded without a fingerprint has no flapping budget to use.
  # The budget is the patient's own: fingerprints are 64 bits, and another
  # patient's treatments must not use it up, collision or not.
  defp recent_for_fingerprint(_patient, {nil, _executor}, _acted, _since), do: 0

  defp recent_for_fingerprint(patient, {fingerprint, executor}, acted, since),
    do:
      count(
        from t in Treatment,
          where:
            t.patient == ^patient and t.fingerprint == ^fingerprint and
              fragment("coalesce(?, 'patient')", t.executor) == ^executor and t.state in ^acted and
              fragment("coalesce(?, ?)", t.started_at, t.inserted_at) > ^since and
              not (t.state == "rolled_back" and
                     fragment(
                       "EXISTS (SELECT 1 FROM unnest(?) s WHERE s->>'outcome' LIKE 'rejected%') AND NOT EXISTS (SELECT 1 FROM unnest(?) s WHERE s->>'outcome' IS NOT NULL AND s->>'outcome' NOT LIKE 'rejected%')",
                       t.steps,
                       t.steps
                     ))
      )

  # The patient's connected sessions, oldest first.
  defp sessions(patient) do
    Healer.SessionRegistry
    |> Registry.lookup(patient)
    |> Enum.map(fn {_pid, meta} -> meta end)
    |> Enum.sort_by(&connected_at/1)
  end

  defp connected_at(%{connected_at: %DateTime{} = at}), do: DateTime.to_unix(at, :microsecond)
  defp connected_at(_meta), do: 0

  # The patient's sessions whose certificate is of the executor's kind: what a
  # Hello declares (its remedies, its probe kind) never decides this.
  defp sessions(patient, executor),
    do: Enum.filter(sessions(patient), &Runbooks.allows?(executor, &1[:principal], patient))

  # Of those, the session that offers the most of these remedies (all of
  # them, if one does), oldest first on a tie; nil without a session.
  defp bind(patient, executor, remedies) do
    patient
    |> sessions(executor)
    |> Enum.max_by(
      &Enum.count(Enum.uniq(remedies), fn r -> Map.has_key?(descriptors(&1), r) end),
      fn -> nil end
    )
  end

  # One session's remedy descriptors, by name.
  defp descriptors(nil), do: %{}
  defp descriptors(meta), do: Map.new(meta[:descriptors] || [], &{to_string(&1.name), &1})

  # At approval the bound session may be gone (the probe reconnected). Another
  # session of the patient, of the runbook's executor kind, may take over only
  # if it offers every step with the
  # reversibility the policy saw and no higher level.
  defp rebind(%Treatment{} = t) do
    sessions = sessions(t.patient, Runbooks.load_executor(t.executor))

    if t.session_id && Enum.any?(sessions, &(&1[:session_id] == t.session_id)) do
      {:ok, t}
    else
      case Enum.find(sessions, &same_offer?(t, descriptors(&1))) do
        nil ->
          :error

        meta ->
          {:ok, _} =
            IntentLog.append(t.id, "rebound", %{from: t.session_id, to: meta[:session_id]})

          {:ok, t |> Ecto.Changeset.change(session_id: meta[:session_id]) |> Repo.update!()}
      end
    end
  end

  # The gate's checks at approval: no other treatment of the patient in
  # flight that holds this one off (in_flight?/3: the app's own doesn't
  # hold off another executor's), then the kill switch and the guards of
  # Policy.decide (frozen, budgets, verdict) with the current context.
  defp recheck(%Treatment{} = t) do
    if in_flight?(t.patient, Runbooks.load_executor(t.executor), t.id) do
      {:deny, :busy}
    else
      session = Enum.find(sessions(t.patient), &(&1[:session_id] == t.session_id))
      steps = Enum.map(t.steps, &%{remedy: &1["remedy"], params: &1["params"]})

      scope = %{
        senders: Enum.map(t.senders || [], &Runbooks.load_executor/1),
        executor: Runbooks.load_executor(t.executor),
        security?: t.security
      }

      Policy.recheck(steps, context(t, descriptors(session), scope))
    end
  end

  defp same_offer?(t, descriptors) do
    found = Enum.map(t.steps, &descriptors[&1["remedy"]])

    nil not in found and Policy.level(found) <= (t.level || 0) and
      Enum.zip(t.steps, found)
      |> Enum.all?(fn {st, d} -> st["reversibility"] == Atom.to_string(d.reversibility) end)
  end

  defp cfg(key), do: Application.fetch_env!(:healer, :healing)[key]
end
