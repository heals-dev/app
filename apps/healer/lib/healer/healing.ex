defmodule Healer.Healing do
  @moduledoc """
  From incident to treatment. Listens to incidents opening and updating
  (`[:healer, :incident, :opened | :updated]` telemetry) and, one at a time:

  1. skips the incident if a treatment for it is running or was proposed
     within the cooldown, or if the patient already has one running;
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
     `:suggest` wait for `approve/2`.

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

  Config: `config :healer, :healing` (window, settle and step timings,
  `mode`, per-patient `modes`, `kill_switch`, `limits`, `cooldown_ms`).
  """
  use GenServer

  require Logger

  import Ecto.Query

  alias Healer.Healing.{Executor, Health, IntentLog, Policy, Runbooks, Signer, Treatment}
  alias Healer.Incidents.{Incident, SignalEvent}
  alias Healer.Learning
  alias Healer.LogText
  alias Healer.ProbeLink.TLS
  alias Healer.Repo

  @active ~w(approved applying verifying rolling_back)
  @events [[:healer, :incident, :opened], [:healer, :incident, :updated]]

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Approves a treatment waiting for a human, and starts it. The policy gate's
  checks run again first (`Healer.Healing.Policy.recheck/2`): a treatment is
  refused with `{:policy, why}` when the patient has another treatment in
  flight (`:busy`), is frozen, is past its budget, or its verdict is no
  longer degraded, whatever held when it was proposed.

  `by:` names who approved it, for the intent log and the incident report
  (default `"operator"`, capped at 64 bytes).
  """
  @spec approve(Ecto.UUID.t(), keyword()) ::
          :ok
          | {:error,
             :not_found
             | :probe_changed
             | {:not_awaiting, String.t()}
             | {:policy, atom() | String.t()}}
  def approve(id, opts \\ []),
    do: GenServer.call(__MODULE__, {:approve, id, who(opts[:by] || "operator")})

  @max_steps 8
  @max_params_bytes 4_096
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
  candidate (`Healer.Learning`). Phase 3's Planner proposes through here too.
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

    t = t |> Ecto.Changeset.change(changes) |> Repo.update!()

    if state in @finished,
      do: :telemetry.execute([:healer, :treatment, :finished], %{}, %{treatment: t})

    t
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

    {:ok, %{}}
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
  @spec pending() :: non_neg_integer()
  def pending, do: :ets.info(@pending, :size)

  @impl true
  def handle_cast({:incident_id, id}, s) do
    case :ets.take(@pending, id) do
      [{^id, incident}] -> handle_cast({:incident, incident}, s)
      [] -> {:noreply, s}
    end
  end

  def handle_cast({:incident, %Incident{status: "open"} = incident}, s) do
    consider(incident)
    {:noreply, s}
  rescue
    e ->
      Logger.error(
        "healer: could not consider incident #{LogText.quoted(incident.id)}: #{LogText.quoted(Exception.message(e))}"
      )

      {:noreply, s}
  end

  def handle_cast({:incident, _closed}, s), do: {:noreply, s}

  @impl true
  def handle_call({:approve, _id, nil}, _from, s), do: {:reply, {:error, :invalid_by}, s}

  def handle_call({:approve, id, by}, _from, s) do
    case Repo.get(Treatment, id) do
      nil ->
        {:reply, {:error, :not_found}, s}

      %Treatment{state: state} = t when state in ["awaiting_approval", "suggested"] ->
        with {:ok, t} <- rebind(t),
             :ok <- recheck(t) do
          t = set_state!(t, "approved")
          {:ok, _} = IntentLog.append(t.id, "approved", %{by: by})
          start(t)
          {:reply, :ok, s}
        else
          :error ->
            {:reply, {:error, :probe_changed}, s}

          {:deny, why} ->
            Logger.warning(
              "healer: approval of #{LogText.quoted(t.id)} refused: #{LogText.quoted(why)}"
            )

            {:reply, {:error, {:policy, why}}, s}
        end

      %Treatment{state: state} ->
        {:reply, {:error, {:not_awaiting, state}}, s}
    end
  end

  # A proposal that can't be recorded is the caller's error, never a crash of
  # this process (a restart would interrupt every treatment in flight).
  def handle_call({:propose, incident_id, steps, opts}, _from, s) do
    {:reply, operator_proposal(incident_id, steps, opts), s}
  rescue
    e ->
      Logger.error("healer: proposal not recorded: #{LogText.quoted(Exception.message(e))}")
      {:reply, {:error, :not_recorded}, s}
  end

  defp operator_proposal(incident_id, steps, opts) do
    with {:ok, by} <- by(opts[:by]),
         {:ok, steps} <- operator_steps(steps),
         {:ok, executor, senders} <- scope(opts),
         {:ok, incident} <- open_incident(incident_id) do
      if active_for_patient?(incident.patient) do
        {:error, :busy}
      else
        plan = %{
          name: "(operator)",
          reason: "proposed by #{by}",
          steps: steps,
          executor: executor,
          senders: senders,
          origin: "operator",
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

  defp active_for_patient?(patient),
    do: Repo.exists?(from t in Treatment, where: t.patient == ^patient and t.state in @active)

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
  defp interrupt_leftovers do
    from(t in Treatment, where: t.state in @active)
    |> Repo.update_all(set: [state: "interrupted", reason: "the healer stopped mid-treatment"])
  rescue
    _ -> :ok
  end

  defp consider(incident) do
    with false <- busy?(incident),
         {:ok, plan} <- Runbooks.match(incident, senders(incident)) do
      propose(incident, plan)
    end
  end

  defp busy?(incident) do
    cooldown = DateTime.add(DateTime.utc_now(), -cfg(:cooldown_ms), :millisecond)

    Repo.exists?(
      from t in Treatment,
        where:
          (t.incident_id == ^incident.id and (t.state in @active or t.inserted_at > ^cooldown)) or
            (t.patient == ^incident.patient and t.state in @active)
    )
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
    known = Enum.map(steps, &descriptors[&1.remedy]) |> Enum.reject(&is_nil/1)

    {decision, why} =
      steps
      |> Policy.decide(context(incident, descriptors))
      |> Policy.tighten(%{
        origin: plan[:origin] || "runbook",
        state: plan[:state],
        level: Policy.level(known),
        reversible?: Enum.all?(known, &(&1.reversibility != :forward_only))
      })

    advice = advice(incident)

    t =
      Repo.insert!(%Treatment{
        patient: incident.patient,
        incident_id: incident.id,
        fingerprint: incident.fingerprint,
        runbook: plan.name,
        executor: Runbooks.dump_executor(plan.executor),
        senders: Enum.map(plan.senders, &Runbooks.dump_executor/1),
        level: Policy.level(known),
        steps:
          Enum.map(steps, fn st ->
            d = descriptors[st.remedy]

            %{
              "remedy" => st.remedy,
              "params" => st.params,
              "reversibility" => d && Atom.to_string(d.reversibility)
            }
          end),
        state: state_for(decision),
        session_id: session && session[:session_id],
        decision: Atom.to_string(decision),
        reason: LogText.cap("#{plan.reason} (#{why})", @reason_bytes),
        origin: plan[:origin] || "runbook",
        proposed_by: plan[:by],
        advice: advice
      })

    {:ok, _} =
      IntentLog.append(t.id, "proposed", %{
        incident: incident.id,
        runbook: plan.name,
        decision: decision,
        why: why,
        session: t.session_id,
        steps: t.steps,
        origin: t.origin,
        by: t.proposed_by,
        advice: advice
      })

    Logger.info(
      "healer: #{LogText.quoted(incident.patient)} #{LogText.quoted(plan.name)}: #{decision} (#{LogText.quoted(why)})"
    )

    if advice,
      do:
        Logger.info(
          "healer: #{LogText.quoted(incident.patient)} advice: #{LogText.quoted(advice)}"
        )

    if decision == :auto, do: start(t)
    t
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

  defp context(incident, descriptors) do
    limits = cfg(:limits)
    since = DateTime.add(DateTime.utc_now(), -limits.window_ms, :millisecond)
    acted = ~w(approved applying verifying kept rolling_back rolled_back rollback_failed)

    %{
      mode: Map.get(cfg(:modes), incident.patient, cfg(:mode)),
      kill_switch?: cfg(:kill_switch),
      signer_ready?: Signer.ready?(),
      plaintext_link?: not TLS.acting?(Application.fetch_env!(:healer, :probe_link)),
      verdict: Health.verdict(incident.patient),
      descriptors: descriptors,
      frozen?:
        Repo.exists?(
          from t in Treatment,
            where:
              t.patient == ^incident.patient and t.state in ["rollback_failed", "interrupted"]
        ),
      recent_for_patient:
        count(
          from t in Treatment,
            where: t.patient == ^incident.patient and t.state in ^acted and t.inserted_at > ^since
        ),
      recent_for_fingerprint:
        recent_for_fingerprint(incident.patient, incident.fingerprint, acted, since),
      limits: limits
    }
  end

  defp count(query), do: Repo.aggregate(query, :count)

  # A treatment recorded without a fingerprint has no flapping budget to use.
  # The budget is the patient's own: fingerprints are 64 bits, and another
  # patient's treatments must not use it up, collision or not.
  defp recent_for_fingerprint(_patient, nil, _acted, _since), do: 0

  defp recent_for_fingerprint(patient, fingerprint, acted, since),
    do:
      count(
        from t in Treatment,
          where:
            t.patient == ^patient and t.fingerprint == ^fingerprint and t.state in ^acted and
              t.inserted_at > ^since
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
  # flight, then the guards of Policy.decide with the current context.
  defp recheck(%Treatment{} = t) do
    busy? =
      Repo.exists?(
        from o in Treatment,
          where: o.patient == ^t.patient and o.state in @active and o.id != ^t.id
      )

    if busy? do
      {:deny, :busy}
    else
      session = Enum.find(sessions(t.patient), &(&1[:session_id] == t.session_id))
      steps = Enum.map(t.steps, &%{remedy: &1["remedy"], params: &1["params"]})
      Policy.recheck(steps, context(t, descriptors(session)))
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
