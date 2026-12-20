defmodule Healer.Healing.Executor do
  @moduledoc """
  Drives one approved treatment through its state machine
  (`Healer.Healing.Treatment`). It is the only part of the healer that sends
  treatment steps, and it does so one step at a time:

  0. Read the healer's kill switch. On: send no further step, log
     `kill_switch`, and roll back what was applied (below).
  1. Write the intent to the log (`apply_intent`), with the step and whether
     it can be undone, *before* sending anything.
  2. Sign the step (`Healer.Healing.Signer`) and send it to the probe session
     the treatment is bound to (the one whose descriptors the policy gate
     decided on). If that session is gone, the step is not sent anywhere else.
  3. Wait for that session's `TreatmentResult`; results from any other session
     are ignored, except one its probe sent again after a reconnect
     (protocol 1.4): it names the bound session and comes from the same
     sender, and the treatment is bound to the new session (`rebound`). Applied: record the undo ref and go on. Rejected or failed:
     roll back. No answer in time: the step's outcome is `unknown` (the probe
     may still apply it), and the treatment rolls back what it knows of.
  4. After the last step, wait a short grace (the change taking effect, e.g. a
     rollout replacing pods) and then the settle window, and take the verdict
     over failures after the grace, counting only those from the runbook's
     senders and its executor (`Healer.Healing.Runbooks.verifiers/2`): a
     principal the runbook leaves out can't have the treatment undone.
     `:healthy` keeps the treatment; anything else rolls it back, except a
     treatment with a containment step (config `:healing`,
     `containment_remedies`, default `isolate_workload`, `deny_egress`,
     `quarantine_pod`): it cuts off a
     workload that may be compromised rather than repairing it, so the
     contained workload, or its siblings, looking unhealthy is no reason to
     let it out. Such a treatment is kept (`contained`, with the verdict),
     and only a person lifts it.

  Rolling back undoes the applied steps that can be undone, newest first.
  Forward-only steps (a restart) can't be undone and are noted. A containment
  step is never undone by a rollback either, whatever started it (a later
  step rejected or failed, the kill switch between steps, a step answered
  late): it is noted (`containment_kept`), the other steps are undone, and
  the treatment ends `kept`, saying containment stays and only a person
  lifts it (as after the settle window). If an undo
  fails, the treatment ends `rollback_failed` and the patient is frozen: the
  policy gate allows nothing more until a human looks.

  A step with an `unknown` outcome keeps the treatment open for `late_result_ms`
  (config `:healing`, default 60 s: a probe admits a step until its expiry
  plus 30 s of clock skew, then runs it with a deadline). A late `APPLIED`
  from the bound session is recorded and undone like any applied step (a
  containment step is kept, as above); any
  other late answer settles the step. If no answer comes, the treatment ends
  `interrupted` and the patient is frozen: it is never recorded as rolled
  back while a change may still be in place. A step that was never sent (the
  session was gone) is known not to have run and is an ordinary failure.

  An outcome or reject reason this healer doesn't know (a newer probe, or
  a bad one) is recorded as `unrecognized` and counts as a failure.

  Evidence a step brings (`TreatmentResult.evidence`: a security
  treatment's first steps) is kept before the next step is sent
  (`Healer.Healing.Evidence`); an evidence step without evidence, or whose
  evidence can't be kept, fails, so nothing acts before its evidence is
  recorded.

  A probe's strings are capped as its result comes in, before they reach the
  intent log, the treatment or a log line: `detail` at 1024 bytes and
  `undo_ref` at 256, both cut on a character boundary. A probe's own
  undo_refs are short ids; one cut to fit no longer names its undo, so its
  rollback is refused and the treatment ends `rollback_failed`.
  """
  use GenServer, restart: :temporary

  require Logger

  alias Healer.Healing
  alias Healer.Healing.{Evidence, Health, IntentLog, Runbooks, Signer, Treatment}
  alias Healer.LogText
  alias HealProtocol.{Convert, JSON}
  alias Heals.V1

  @rollback_index 1000

  # Caps on the strings of a probe's TreatmentResult, in bytes.
  @detail_bytes 1024
  @ref_bytes 256

  def start_link(%Treatment{} = t),
    do:
      GenServer.start_link(__MODULE__, t,
        name: {:via, Registry, {Healer.TreatmentRegistry, t.id, t.patient}}
      )

  @impl true
  def init(%Treatment{} = t) do
    send(self(), :next)

    {:ok,
     %{
       t: t,
       index: 0,
       applied: [],
       waiting: nil,
       applied_at: nil,
       unknown: %{},
       late_timer: nil,
       contained: [],
       reason: nil,
       # Who the bound session's sender is: a result sent again on another
       # session is taken only from the same sender.
       principal: principal_of(t)
     }}
  end

  @impl true
  def handle_info(:next, %{index: i, t: t} = s) when i < length(t.steps) do
    if cfg(:kill_switch) == true do
      # Not "kill_switch": that name is the operator's record of the switch,
      # which the healer restores at boot.
      log(s, "stopped_by_kill_switch", %{step: i})
      {:noreply, rollback(s, "kill switch on before step #{i}")}
    else
      {:noreply, apply_step(s, i)}
    end
  end

  def handle_info(:next, s) do
    grace = cfg(:grace_ms) || 0
    settle = cfg(:settle_ms)
    log(s, "verifying", %{grace_ms: grace, settle_ms: settle})

    case settle_plan(settle, grace, observe_ms()) do
      {:verify, after_ms} ->
        Process.send_after(self(), :verify, after_ms)
        {:noreply, %{s | t: Healing.set_state!(s.t, "verifying"), applied_at: DateTime.utc_now()}}

      {:observe, after_ms} ->
        Process.send_after(self(), :observe, after_ms)
        why = "observing with no settle limit: the fix stays in place"
        {:noreply, %{s | t: Healing.set_state!(s.t, "verifying", why), applied_at: DateTime.utc_now()}}
    end
  end

  # With no settle limit, the fix is never rolled back on a timer. Each observe tick
  # records the health verdict and carries on, so a team sees what is happening.
  def handle_info(:observe, s) do
    since = DateTime.add(s.applied_at, cfg(:grace_ms) || 0, :millisecond)
    senders = Runbooks.verifiers(s.t.senders, s.t.executor)
    opts = [since: since, senders: senders] ++ required(s.t)
    e = Health.evaluate(s.t.patient, opts)

    log(s, "observed", %{verdict: Atom.to_string(e.verdict), rules: evidence(e)})
    Process.send_after(self(), :observe, observe_ms())
    {:noreply, s}
  end

  def handle_info(:verify, s) do
    since = DateTime.add(s.applied_at, cfg(:grace_ms) || 0, :millisecond)

    senders = Runbooks.verifiers(s.t.senders, s.t.executor)
    opts = [since: since, senders: senders] ++ required(s.t)

    case Health.evaluate(s.t.patient, opts) do
      %{verdict: :healthy} = e ->
        log(s, "kept", %{verdict: "healthy", rules: evidence(e)})
        {:stop, :normal, %{s | t: Healing.set_state!(s.t, "kept")}}

      %{verdict: verdict} = e ->
        not_healthy(s, verdict, e)
    end
  end

  def handle_info(
        {:treatment_result, session_id, %V1.TreatmentResult{step_index: i} = r},
        %{waiting: {i, timer, _sent?}, t: %Treatment{session_id: session_id}} = s
      )
      when is_binary(session_id) do
    Process.cancel_timer(timer)
    s = %{s | waiting: nil}
    r = bounded(r)

    cond do
      i >= @rollback_index -> {:noreply, rolled_back_step(s, r)}
      r.outcome == :OUTCOME_APPLIED -> {:noreply, applied(s, i, r)}
      true -> {:noreply, rollback(failed(s, i, outcome(r)), "step #{i} #{outcome(r)}")}
    end
  end

  # A late answer, from the bound session, for a step whose outcome is
  # unknown: kept, and settled when the rollback has nothing else in flight.
  def handle_info(
        {:treatment_result, session_id, %V1.TreatmentResult{step_index: i} = r},
        %{t: %Treatment{session_id: session_id}, unknown: unknown} = s
      )
      when is_binary(session_id) and is_map_key(unknown, i) and
             :erlang.map_get(i, unknown) == :pending do
    r = bounded(r)
    log(s, "late_result", %{step: i, outcome: outcome(r)})
    s = %{s | unknown: Map.put(unknown, i, r)}

    case s.index do
      {:awaiting_late, status} -> {:noreply, settle_late(s, status)}
      _ -> {:noreply, s}
    end
  end

  # An unexpected result, or one from a session this treatment isn't bound to.
  def handle_info({:treatment_result, _session_id, _r}, s), do: {:noreply, s}

  # A result the probe sent again after a reconnect (protocol 1.4): it names
  # the session its step arrived on. Taken only when that is the bound
  # session and it came from the same sender, and only when it settles
  # something (the step waited for, or one whose outcome is unknown). The
  # treatment is then bound to the new session, so its next steps and any
  # rollback go to the probe that ran the earlier ones.
  def handle_info({:redelivered_result, to, principal, %V1.TreatmentResult{} = r}, s)
      when is_binary(to) do
    if is_binary(s.principal) and principal == s.principal and
         r.session_id == s.t.session_id and wanted?(s, r.step_index) do
      t = Healing.rebind_running!(s.t, to, "result_redelivered")
      handle_info({:treatment_result, to, r}, %{s | t: t})
    else
      {:noreply, s}
    end
  end

  def handle_info({:step_timeout, i}, %{waiting: {i, _, sent?}} = s) do
    s = %{s | waiting: nil}

    cond do
      i >= @rollback_index ->
        {:noreply,
         rolled_back_step(s, %V1.TreatmentResult{
           step_index: i,
           outcome: :OUTCOME_FAILED,
           detail: "no answer"
         })}

      # Never sent: it can't have run.
      not sent? ->
        {:noreply, rollback(failed(s, i, "not sent"), "step #{i} could not be sent")}

      # Sent, no answer: the probe may still apply it.
      true ->
        log(s, "step_unknown", %{step: i})
        t = Healing.update_step!(s.t, i, %{"outcome" => "unknown"})
        s = %{s | t: t, unknown: Map.put(s.unknown, i, :pending)}
        {:noreply, rollback(s, "step #{i} got no answer")}
    end
  end

  def handle_info(:late_deadline, %{index: {:awaiting_late, _}} = s) do
    steps = s.unknown |> Map.keys() |> Enum.sort()
    log(s, "outcome_unknown", %{steps: steps})

    Logger.error(
      "healer: treatment #{LogText.quoted(s.t.id)} has steps #{LogText.quoted(steps)} with unknown outcome; patient frozen"
    )

    {:stop, :normal,
     %{s | t: Healing.set_state!(s.t, "interrupted", "step outcome unknown: no answer")}}
  end

  def handle_info(:late_deadline, s), do: {:noreply, s}

  def handle_info({:step_timeout, _}, s), do: {:noreply, s}

  def handle_info(:stop, s), do: {:stop, :normal, s}

  defp not_healthy(s, verdict, e) do
    if contains?(s) do
      log(s, "contained", %{verdict: Atom.to_string(verdict), rules: evidence(e)})
      why = "containment kept (verdict #{verdict}); only a person lifts it"
      {:stop, :normal, %{s | t: Healing.set_state!(s.t, "kept", why)}}
    else
      log(s, "not_healthy", %{verdict: Atom.to_string(verdict), rules: evidence(e)})
      {:noreply, rollback(s, "verdict #{verdict} after the settle window")}
    end
  end

  defp wanted?(%{waiting: {i, _, _}}, i), do: true
  defp wanted?(%{unknown: unknown}, i), do: Map.get(unknown, i) == :pending

  # The sender (Healer.ProbeLink.Session.principal/2) of the bound session.
  defp principal_of(%Treatment{session_id: nil}), do: nil

  defp principal_of(%Treatment{patient: patient, session_id: sid}) do
    Healer.SessionRegistry
    |> Registry.lookup(patient)
    |> Enum.find_value(fn {_pid, meta} -> if meta[:session_id] == sid, do: meta[:principal] end)
  end

  # Whether an applied step is a containment remedy.
  defp contains?(s), do: Enum.any?(s.applied, &containment?(Enum.at(s.t.steps, &1)))

  defp containment?(step),
    do:
      step["remedy"] in (cfg(:containment_remedies) ||
                           ["isolate_workload", "deny_egress", "quarantine_pod"])

  defp apply_step(%{t: t} = s, i) do
    step = Enum.at(t.steps, i)
    s = %{s | t: Healing.set_state!(t, "applying")}

    log(s, "apply_intent", %{
      step: i,
      remedy: step["remedy"],
      params: step["params"],
      undo: step["reversibility"]
    })

    send_step(s, i, :ACTION_APPLY, step["remedy"], step["params"], "")
  end

  # An applied step that brought evidence (a security treatment's first
  # steps, Healer.Healing.Evidence) has it kept before anything else runs; an
  # evidence step without evidence, or whose evidence can't be kept, fails,
  # and the treatment goes no further.
  defp applied(s, i, r) do
    case keep_evidence(s, i, r) do
      :ok ->
        record_applied(s, i, r)

      {:error, why} ->
        rollback(failed(s, i, "evidence_#{why}"), "step #{i}: evidence #{why}")
    end
  end

  defp keep_evidence(s, i, r) do
    cond do
      r.evidence != nil ->
        with {:ok, _} <- Evidence.store(s.t.id, i, r.evidence), do: :ok

      Enum.at(s.t.steps, i)["added"] == "evidence" ->
        {:error, :no_evidence}

      true ->
        :ok
    end
  end

  defp record_applied(s, i, r) do
    log(s, "applied", %{
      step: i,
      undo_ref: r.undo_ref,
      duration_ms: r.duration_ms,
      detail: r.detail
    })

    t = Healing.update_step!(s.t, i, applied_step("applied", r))
    send(self(), :next)
    %{s | t: t, index: i + 1, applied: [i | s.applied]}
  end

  # An applied step's record: the probe's detail (capped, `bounded/1`) is
  # kept, as it may say what the change didn't do (heal-k8s: connections
  # opened before an isolation policy may survive it).
  defp applied_step(outcome, r) do
    step = %{"outcome" => outcome, "undo_ref" => r.undo_ref}
    if r.detail in [nil, ""], do: step, else: Map.put(step, "detail", r.detail)
  end

  defp failed(s, i, why) do
    log(s, "step_failed", %{step: i, outcome: why})
    %{s | t: Healing.update_step!(s.t, i, %{"outcome" => why})}
  end

  # Undo applied steps newest first; forward-only and containment steps are
  # noted and skipped.
  defp rollback(s, reason) do
    log(s, "rollback_intent", %{reason: reason, steps: s.applied})
    s = %{s | t: Healing.set_state!(s.t, "rolling_back", reason)}
    next_undo(%{s | applied: s.applied, index: :rolling_back, reason: reason}, :ok)
  end

  # Nothing left to undo, but a step's outcome is still unknown: settle what
  # came in late, or wait for it.
  defp next_undo(%{applied: [], unknown: unknown} = s, status) when map_size(unknown) > 0,
    do: settle_late(s, status)

  # A failed undo freezes the patient (a person looks, and lifts any
  # containment); otherwise a kept containment step ends the treatment kept.
  defp next_undo(%{applied: [], contained: [_ | _]} = s, :ok) do
    log(s, "rolled_back", %{containment_kept: Enum.sort(s.contained)})
    why = "containment kept (#{s.reason}); only a person lifts it"
    send(self(), :stop)
    %{s | t: Healing.set_state!(s.t, "kept", why), index: {:done, :ok}}
  end

  defp next_undo(%{applied: []} = s, status) do
    {state, event} =
      if status == :ok,
        do: {"rolled_back", "rolled_back"},
        else: {"rollback_failed", "rollback_failed"}

    log(s, event, %{})

    if state == "rollback_failed",
      do:
        Logger.error("healer: rollback failed for #{LogText.quoted(s.t.patient)}; patient frozen")

    send(self(), :stop)
    %{s | t: Healing.set_state!(s.t, state), index: {:done, status}}
  end

  defp next_undo(%{applied: [i | rest]} = s, status) do
    step = Enum.at(s.t.steps, i)

    cond do
      # Containment: only a person lifts it, never a rollback; a forward-only
      # one (quarantine_pod) is containment kept too, not just not undone.
      containment?(step) ->
        log(s, "containment_kept", %{step: i, remedy: step["remedy"]})
        next_undo(%{s | applied: rest, contained: [i | s.contained]}, status)

      step["reversibility"] == "forward_only" ->
        log(s, "cannot_undo", %{step: i, remedy: step["remedy"]})
        next_undo(%{s | applied: rest}, status)

      true ->
        s = %{s | applied: rest, index: {:undoing, i, status}}
        send_step(s, @rollback_index + i, :ACTION_ROLLBACK, step["remedy"], %{}, step["undo_ref"])
    end
  end

  # Late answers that came in: an APPLIED step joins the steps to undo; any
  # other answer settles it. Steps still without an answer are waited for,
  # until :late_deadline.
  defp settle_late(s, status) do
    {answered, pending} = Enum.split_with(s.unknown, fn {_i, v} -> v != :pending end)

    s =
      Enum.reduce(answered, %{s | unknown: Map.new(pending)}, fn {i, r}, s ->
        if r.outcome == :OUTCOME_APPLIED do
          log(s, "applied_late", %{step: i, undo_ref: r.undo_ref, detail: r.detail})
          t = Healing.update_step!(s.t, i, applied_step("applied_late", r))

          %{s | t: t, applied: [i | s.applied]}
        else
          %{s | t: Healing.update_step!(s.t, i, %{"outcome" => outcome(r)})}
        end
      end)

    cond do
      s.applied != [] ->
        next_undo(s, status)

      s.unknown == %{} ->
        next_undo(s, status)

      true ->
        timer =
          s.late_timer ||
            Process.send_after(self(), :late_deadline, cfg(:late_result_ms) || 60_000)

        %{s | index: {:awaiting_late, status}, late_timer: timer}
    end
  end

  defp rolled_back_step(%{index: {:undoing, i, status}} = s, r) do
    ok? = r.outcome == :OUTCOME_ROLLED_BACK

    log(s, if(ok?, do: "undone", else: "undo_failed"), %{
      step: i,
      outcome: outcome(r),
      detail: r.detail
    })

    t =
      Healing.update_step!(s.t, i, %{"outcome" => if(ok?, do: "rolled_back", else: "undo_failed")})

    next_undo(%{s | t: t}, if(ok?, do: status, else: :failed))
  end

  defp send_step(s, index, action, remedy, params, undo_ref) do
    now = DateTime.utc_now()

    step = %V1.TreatmentStep{
      treatment_id: s.t.id,
      step_index: index,
      patient: s.t.patient,
      action: action,
      remedy: remedy,
      params: JSON.to_struct(params || %{}),
      undo_ref: undo_ref,
      issued_at: Convert.timestamp(now),
      expires_at: Convert.timestamp(DateTime.add(now, step_timeout(remedy), :millisecond)),
      nonce: :crypto.strong_rand_bytes(16),
      # Probes admit a step only on the session it was issued for (1.3).
      session_id: s.t.session_id || ""
    }

    timer = Process.send_after(self(), {:step_timeout, index}, step_timeout(remedy))

    sent? =
      with {:ok, envelope} <- Signer.sign(step),
           {:ok, stream} <- stream_for(s.t, remedy) do
        try do
          GRPC.Server.send_reply(stream, %V1.HealerMessage{
            body: {:treatment, %V1.TreatmentRequest{envelope: envelope}}
          })

          true
        rescue
          # The probe doesn't read: the send gave up after send_timeout (the
          # step is queued and may still go out). Its timeout decides.
          GRPC.RPCError -> true
        catch
          # The stream ended under us: the step may or may not have gone out.
          :exit, _ -> true
        end
      else
        {:error, why} ->
          log(s, "not_sent", %{step: index, reason: Atom.to_string(why)})
          false
      end

    # Not sent: the timeout handles it as a step that can't have run.
    %{s | waiting: {index, timer, sent?}}
  end

  # Only the bound session, and only if it still offers the remedy.
  defp stream_for(%Treatment{session_id: nil}, _remedy), do: {:error, :no_probe}

  defp stream_for(%Treatment{patient: patient, session_id: session_id}, remedy) do
    Healer.SessionRegistry
    |> Registry.lookup(patient)
    |> Enum.find_value({:error, :probe_gone}, fn {_pid, meta} ->
      offered = Enum.map(meta[:remedies] || [], &to_string/1)

      if meta[:session_id] == session_id and remedy in offered and meta[:stream],
        do: {:ok, meta.stream}
    end)
  end

  # A crash mid-treatment leaves the probe in a state nobody has checked: the
  # treatment ends `interrupted` and the patient is frozen until a human looks.
  @impl true
  def terminate(:normal, _s), do: :ok
  def terminate(:shutdown, _s), do: :ok
  def terminate({:shutdown, _}, _s), do: :ok

  def terminate(reason, s) do
    Logger.error(
      "healer: treatment #{LogText.quoted(s.t.id)} interrupted: #{LogText.quoted(reason)}"
    )

    Healing.set_state!(s.t, "interrupted", "executor crashed")
    IntentLog.append(s.t.id, "interrupted", %{reason: inspect(reason, limit: 5)})
  rescue
    _ -> :ok
  end

  # The probe's result made safe to act on: strings capped before anything
  # stores or logs them, and enum values this healer doesn't know (protobuf
  # decodes them as integers) named `unrecognized`. An unrecognized outcome
  # is not APPLIED or ROLLED_BACK, so it counts as a failure.
  defp bounded(%V1.TreatmentResult{} = r),
    do: %{
      r
      | outcome: known(r.outcome, :OUTCOME_UNRECOGNIZED),
        reject_reason: known(r.reject_reason, :REJECT_REASON_UNRECOGNIZED),
        detail: LogText.cap(r.detail || "", @detail_bytes),
        undo_ref: LogText.cap(r.undo_ref || "", @ref_bytes)
    }

  defp known(v, _unrecognized) when is_atom(v) and not is_nil(v), do: v
  defp known(_v, unrecognized), do: unrecognized

  defp outcome(%V1.TreatmentResult{outcome: o, reject_reason: rr, detail: d}) do
    base = o |> Atom.to_string() |> String.replace_prefix("OUTCOME_", "") |> String.downcase()

    cond do
      o == :OUTCOME_REJECTED ->
        reason =
          rr
          |> Atom.to_string()
          |> String.replace_prefix("REJECT_REASON_", "")
          |> String.downcase()

        # The probe may say why its remedy refused (heal-k8s: no revision
        # known to work, or the current one ran stable): kept, capped.
        if d in [nil, ""], do: base <> ":" <> reason, else: base <> ":" <> reason <> ": " <> d

      d not in [nil, ""] ->
        base <> ":" <> d

      true ->
        base
    end
  end

  defp log(s, event, data), do: {:ok, _} = IntentLog.append(s.t.id, event, data)

  # A treatment for a contract breach: the breached rule must be seen to be
  # healthy again, with readings in the settle window.
  defp required(%Treatment{incident_id: id}) when is_binary(id) do
    case Healer.Repo.get(Healer.Incidents.Incident, id) do
      %{kind: "vital", source: "contract/" <> rule} -> [require: rule]
      _ -> []
    end
  end

  defp required(_t), do: []

  # The verdict's evidence for the intent log: each rule's verdict and
  # numbers (at most the contract's 33 rules).
  defp evidence(%{rules: rules} = e) do
    rules
    |> Enum.map(fn r -> Map.new(r, fn {k, v} -> {Atom.to_string(k), json(v)} end) end)
    |> then(&if(e[:why], do: [%{"why" => e.why} | &1], else: &1))
  end

  defp json(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: Atom.to_string(v)
  defp json(v), do: v

  # A containment step may wait for the network plugin to enforce it (heal-k8s
  # --networkpolicy-check) before it answers, so it gets the longer deadline.
  defp step_timeout(remedy) do
    if remedy in (cfg(:containment_remedies) || []),
      do: cfg(:containment_step_timeout_ms) || cfg(:step_timeout_ms),
      else: cfg(:step_timeout_ms)
  end

  defp cfg(key), do: Application.fetch_env!(:healer, :healing)[key]

  defp observe_ms, do: cfg(:observe_ms) || 60_000

  @doc false
  # The verdict after a settle window, or, with no limit (:infinity), observation
  # ticks that never roll back. Pure, so it can be tested.
  def settle_plan(:infinity, grace, observe), do: {:observe, grace + observe}
  def settle_plan(settle, grace, _observe), do: {:verify, grace + settle}
end
