defmodule Healer.Healing.Executor do
  @moduledoc """
  Drives one approved treatment through its state machine
  (`Healer.Healing.Treatment`). It is the only part of the healer that sends
  treatment steps, and it does so one step at a time:

  1. Write the intent to the log (`apply_intent`), with the step and whether
     it can be undone, *before* sending anything.
  2. Sign the step (`Healer.Healing.Signer`) and send it to the probe session
     the treatment is bound to (the one whose descriptors the policy gate
     decided on). If that session is gone, the step is not sent anywhere else.
  3. Wait for that session's `TreatmentResult`; results from any other session
     are ignored. Applied: record the undo ref and go on. Rejected, failed or
     no answer in time: roll back.
  4. After the last step, wait a short grace (the change taking effect, e.g. a
     rollout replacing pods) and then the settle window, and take the verdict
     over failures after the grace: `:healthy` keeps the treatment; anything
     else rolls it back.

  Rolling back undoes the applied steps that can be undone, newest first.
  Forward-only steps (a restart) can't be undone and are noted. If an undo
  fails, the treatment ends `rollback_failed` and the patient is frozen: the
  policy gate allows nothing more until a human looks.
  """
  use GenServer, restart: :temporary

  require Logger

  alias Healer.Healing
  alias Healer.Healing.{Health, IntentLog, Signer, Treatment}
  alias HealProtocol.{Convert, JSON}
  alias Heals.V1

  @rollback_index 1000

  def start_link(%Treatment{} = t),
    do:
      GenServer.start_link(__MODULE__, t,
        name: {:via, Registry, {Healer.TreatmentRegistry, t.id, t.patient}}
      )

  @impl true
  def init(%Treatment{} = t) do
    send(self(), :next)
    {:ok, %{t: t, index: 0, applied: [], waiting: nil, applied_at: nil}}
  end

  @impl true
  def handle_info(:next, %{index: i, t: t} = s) when i < length(t.steps) do
    step = Enum.at(t.steps, i)
    s = %{s | t: Healing.set_state!(t, "applying")}

    log(s, "apply_intent", %{
      step: i,
      remedy: step["remedy"],
      params: step["params"],
      undo: step["reversibility"]
    })

    {:noreply, send_step(s, i, :ACTION_APPLY, step["remedy"], step["params"], "")}
  end

  def handle_info(:next, s) do
    grace = cfg(:grace_ms) || 0
    log(s, "verifying", %{grace_ms: grace, settle_ms: cfg(:settle_ms)})
    Process.send_after(self(), :verify, grace + cfg(:settle_ms))
    {:noreply, %{s | t: Healing.set_state!(s.t, "verifying"), applied_at: DateTime.utc_now()}}
  end

  def handle_info(:verify, s) do
    since = DateTime.add(s.applied_at, cfg(:grace_ms) || 0, :millisecond)

    case Health.verdict(s.t.patient, since: since) do
      :healthy ->
        log(s, "kept", %{verdict: "healthy"})
        {:stop, :normal, %{s | t: Healing.set_state!(s.t, "kept")}}

      verdict ->
        log(s, "not_healthy", %{verdict: Atom.to_string(verdict)})
        {:noreply, rollback(s, "verdict #{verdict} after the settle window")}
    end
  end

  def handle_info(
        {:treatment_result, session_id, %V1.TreatmentResult{step_index: i} = r},
        %{waiting: {i, timer}, t: %Treatment{session_id: session_id}} = s
      )
      when is_binary(session_id) do
    Process.cancel_timer(timer)
    s = %{s | waiting: nil}

    cond do
      i >= @rollback_index -> {:noreply, rolled_back_step(s, r)}
      r.outcome == :OUTCOME_APPLIED -> {:noreply, applied(s, i, r)}
      true -> {:noreply, rollback(failed(s, i, outcome(r)), "step #{i} #{outcome(r)}")}
    end
  end

  # A late or unexpected result (the step already timed out), or one from a
  # session this treatment isn't bound to.
  def handle_info({:treatment_result, _session_id, _r}, s), do: {:noreply, s}

  def handle_info({:step_timeout, i}, %{waiting: {i, _}} = s) do
    s = %{s | waiting: nil}

    if i >= @rollback_index,
      do:
        {:noreply,
         rolled_back_step(s, %V1.TreatmentResult{
           step_index: i,
           outcome: :OUTCOME_FAILED,
           detail: "no answer"
         })},
      else: {:noreply, rollback(failed(s, i, "no answer"), "step #{i} got no answer")}
  end

  def handle_info({:step_timeout, _}, s), do: {:noreply, s}

  def handle_info(:stop, s), do: {:stop, :normal, s}

  defp applied(s, i, r) do
    log(s, "applied", %{step: i, undo_ref: r.undo_ref, duration_ms: r.duration_ms})
    t = Healing.update_step!(s.t, i, %{"outcome" => "applied", "undo_ref" => r.undo_ref})
    send(self(), :next)
    %{s | t: t, index: i + 1, applied: [i | s.applied]}
  end

  defp failed(s, i, why) do
    log(s, "step_failed", %{step: i, outcome: why})
    %{s | t: Healing.update_step!(s.t, i, %{"outcome" => why})}
  end

  # Undo applied steps newest first; forward-only ones are noted and skipped.
  defp rollback(s, reason) do
    log(s, "rollback_intent", %{reason: reason, steps: s.applied})
    s = %{s | t: Healing.set_state!(s.t, "rolling_back", reason)}
    next_undo(%{s | applied: s.applied, index: :rolling_back}, :ok)
  end

  defp next_undo(%{applied: []} = s, status) do
    {state, event} =
      if status == :ok,
        do: {"rolled_back", "rolled_back"},
        else: {"rollback_failed", "rollback_failed"}

    log(s, event, %{})

    if state == "rollback_failed",
      do: Logger.error("healer: rollback failed for #{s.t.patient}; patient frozen")

    send(self(), :stop)
    %{s | t: Healing.set_state!(s.t, state), index: {:done, status}}
  end

  defp next_undo(%{applied: [i | rest]} = s, status) do
    step = Enum.at(s.t.steps, i)

    if step["reversibility"] == "forward_only" do
      log(s, "cannot_undo", %{step: i, remedy: step["remedy"]})
      next_undo(%{s | applied: rest}, status)
    else
      s = %{s | applied: rest, index: {:undoing, i, status}}
      send_step(s, @rollback_index + i, :ACTION_ROLLBACK, step["remedy"], %{}, step["undo_ref"])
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
      expires_at: Convert.timestamp(DateTime.add(now, cfg(:step_timeout_ms), :millisecond)),
      nonce: :crypto.strong_rand_bytes(16),
      # Probes admit a step only on the session it was issued for (1.3).
      session_id: s.t.session_id || ""
    }

    timer = Process.send_after(self(), {:step_timeout, index}, cfg(:step_timeout_ms))

    with {:ok, envelope} <- Signer.sign(step),
         {:ok, stream} <- stream_for(s.t, remedy) do
      try do
        GRPC.Server.send_reply(stream, %V1.HealerMessage{
          body: {:treatment, %V1.TreatmentRequest{envelope: envelope}}
        })
      catch
        :exit, _ -> :ok
      end
    else
      {:error, why} -> log(s, "not_sent", %{step: index, reason: Atom.to_string(why)})
    end

    # Nothing sent: the timeout handles it like a probe that didn't answer.
    %{s | waiting: {index, timer}}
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
    Logger.error("healer: treatment #{s.t.id} interrupted: #{inspect(reason, limit: 5)}")
    Healing.set_state!(s.t, "interrupted", "executor crashed")
    IntentLog.append(s.t.id, "interrupted", %{reason: inspect(reason, limit: 5)})
  rescue
    _ -> :ok
  end

  defp outcome(%V1.TreatmentResult{outcome: o, reject_reason: rr, detail: d}) do
    base = o |> Atom.to_string() |> String.replace_prefix("OUTCOME_", "") |> String.downcase()

    cond do
      o == :OUTCOME_REJECTED ->
        base <>
          ":" <>
          (rr
           |> Atom.to_string()
           |> String.replace_prefix("REJECT_REASON_", "")
           |> String.downcase())

      d not in [nil, ""] ->
        base <> ":" <> d

      true ->
        base
    end
  end

  defp log(s, event, data), do: {:ok, _} = IntentLog.append(s.t.id, event, data)

  defp cfg(key), do: Application.fetch_env!(:healer, :healing)[key]
end
