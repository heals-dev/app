defmodule Healer.Healing.LateResultTest do
  @moduledoc """
  A step that was sent and got no answer in time: its outcome is unknown, the
  probe may still apply it. A late APPLIED is undone; no answer freezes the
  patient. Never recorded as rolled back while a change may be in place.
  """
  use Healer.DataCase, async: false

  alias Healer.Healing.{Executor, IntentLog, Treatment}
  alias Heals.V1

  @moduletag :capture_log

  setup %{patient: p} do
    healing = Application.fetch_env!(:healer, :healing)

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(healing,
        step_timeout_ms: 200,
        containment_step_timeout_ms: 200,
        settle_ms: 100,
        grace_ms: 0,
        late_result_ms: 600
      )
    )

    on_exit(fn -> Application.put_env(:healer, :healing, healing) end)

    # A bound session whose stream hands every step it is sent to this test.
    test = self()

    stream = %{
      __interface__: %{
        send_reply: fn _stream, %V1.HealerMessage{body: {:treatment, req}}, _opts ->
          send(test, {:sent, req})
        end
      }
    }

    {:ok, _} =
      Registry.register(Healer.SessionRegistry, p, %{
        session_id: "bound",
        remedies: ["bump"],
        stream: stream
      })

    :ok
  end

  defp start(p, reversibility \\ "reversible") do
    t =
      Repo.insert!(%Treatment{
        patient: p,
        runbook: "late",
        level: 2,
        steps: [%{"remedy" => "bump", "params" => %{}, "reversibility" => reversibility}],
        state: "approved",
        decision: "auto",
        session_id: "bound"
      })

    {:ok, pid} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})
    {t, pid}
  end

  defp step(%V1.TreatmentRequest{envelope: env}), do: V1.TreatmentStep.decode(env.payload)

  defp events(id), do: id |> IntentLog.for_treatment() |> Enum.map(& &1.event)

  defp wait_state(id, state) do
    eventually(fn -> Repo.get!(Treatment, id).state == state end, 3_000)
    Repo.get!(Treatment, id)
  end

  test "a step applied after its timeout is undone, and recorded so", %{patient: p} do
    {t, pid} = start(p)
    assert_receive {:sent, _apply}, 1_000

    # No answer within the step timeout: the outcome is unknown, not "rolled back".
    eventually(fn -> "step_unknown" in events(t.id) end, 2_000)
    assert [%{"outcome" => "unknown"}] = Repo.get!(Treatment, t.id).steps
    refute Repo.get!(Treatment, t.id).state == "rolled_back"

    # The probe applied it after all.
    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{
         treatment_id: t.id,
         step_index: 0,
         outcome: :OUTCOME_APPLIED,
         undo_ref: "late-ref"
       }}
    )

    # The healer sends the undo for it, with its undo ref.
    assert_receive {:sent, undo}, 2_000
    assert %{step_index: 1000, action: :ACTION_ROLLBACK, undo_ref: "late-ref"} = step(undo)

    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{treatment_id: t.id, step_index: 1000, outcome: :OUTCOME_ROLLED_BACK}}
    )

    t = wait_state(t.id, "rolled_back")
    assert [%{"outcome" => "rolled_back", "undo_ref" => "late-ref"}] = t.steps

    assert events(t.id) ==
             ~w(apply_intent step_unknown rollback_intent late_result applied_late undone rolled_back)
  end

  test "an applied step keeps the probe's detail, capped", %{patient: p} do
    {t, pid} = start(p)
    assert_receive {:sent, _apply}, 1_000

    detail =
      "new connections cut; restart the pods to end older ones " <> String.duplicate("x", 2_000)

    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{
         treatment_id: t.id,
         step_index: 0,
         outcome: :OUTCOME_APPLIED,
         undo_ref: "ref",
         detail: detail
       }}
    )

    eventually(fn -> "applied" in events(t.id) end, 2_000)
    assert [%{"outcome" => "applied", "detail" => kept}] = Repo.get!(Treatment, t.id).steps
    assert byte_size(kept) == 1_024 and String.starts_with?(detail, kept)
    applied = Enum.find(IntentLog.for_treatment(t.id), &(&1.event == "applied"))
    assert applied.data["detail"] == kept
  end

  test "a step its remedy refused keeps the probe's reason", %{patient: p} do
    {t, pid} = start(p)
    assert_receive {:sent, _apply}, 1_000
    why = "deployment shop/checkout: its current revision 8 ran stable; not rolled back"

    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{
         treatment_id: t.id,
         step_index: 0,
         outcome: :OUTCOME_REJECTED,
         reject_reason: :REJECT_REASON_INVALID_PARAMS,
         detail: why
       }}
    )

    t = wait_state(t.id, "rolled_back")
    assert [%{"outcome" => "rejected:invalid_params: " <> ^why}] = t.steps
    assert t.reason =~ "ran stable"
  end

  test "a containment step applied after its timeout is kept, not undone", %{patient: p} do
    healing = Application.fetch_env!(:healer, :healing)
    Application.put_env(:healer, :healing, Keyword.put(healing, :containment_remedies, ["bump"]))

    {t, pid} = start(p)
    assert_receive {:sent, _apply}, 1_000
    eventually(fn -> "step_unknown" in events(t.id) end, 2_000)

    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{
         treatment_id: t.id,
         step_index: 0,
         outcome: :OUTCOME_APPLIED,
         undo_ref: "late-ref"
       }}
    )

    t = wait_state(t.id, "kept")
    refute_receive {:sent, _undo}, 200
    assert t.reason =~ "containment kept"
    assert [%{"outcome" => "applied_late", "undo_ref" => "late-ref"}] = t.steps

    assert events(t.id) ==
             ~w(apply_intent step_unknown rollback_intent late_result applied_late containment_kept rolled_back)
  end

  # A containment step may wait for the network plugin before it answers, so
  # it is issued with, and waited for, its own longer deadline.
  test "a containment step gets the containment deadline", %{patient: p} do
    healing = Application.fetch_env!(:healer, :healing)

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(healing, containment_remedies: ["bump"], containment_step_timeout_ms: 5_000)
    )

    {t, _pid} = start(p)
    assert_receive {:sent, req}, 1_000
    step = step(req)
    valid_ms = (step.expires_at.seconds - step.issued_at.seconds) * 1_000
    assert valid_ms in 4_000..6_000
    # Past the ordinary step timeout (200 ms), still waiting.
    Process.sleep(500)
    refute "step_unknown" in events(t.id)
  end

  test "a late answer from another session is ignored", %{patient: p} do
    {t, pid} = start(p)
    assert_receive {:sent, _}, 1_000
    eventually(fn -> "step_unknown" in events(t.id) end, 2_000)

    send(
      pid,
      {:treatment_result, "other",
       %V1.TreatmentResult{treatment_id: t.id, step_index: 0, outcome: :OUTCOME_APPLIED}}
    )

    t = wait_state(t.id, "interrupted")
    refute "applied_late" in events(t.id)
  end

  test "a late answer that it was not applied settles the step", %{patient: p} do
    {t, pid} = start(p)
    assert_receive {:sent, _}, 1_000
    eventually(fn -> "step_unknown" in events(t.id) end, 2_000)

    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{
         treatment_id: t.id,
         step_index: 0,
         outcome: :OUTCOME_REJECTED,
         reject_reason: :REJECT_REASON_EXPIRED
       }}
    )

    t = wait_state(t.id, "rolled_back")
    assert [%{"outcome" => "rejected:expired"}] = t.steps
    refute_received {:sent, _}
  end

  test "no answer at all: interrupted, the patient frozen, never rolled back", %{patient: p} do
    {t, _pid} = start(p)
    assert_receive {:sent, _}, 1_000

    t = wait_state(t.id, "interrupted")
    assert t.reason == "step outcome unknown: no answer"
    assert [%{"outcome" => "unknown"}] = t.steps
    assert "outcome_unknown" in events(t.id)
    refute "rolled_back" in events(t.id)
  end

  # One grapheme of about 200 KB: a base character and combining marks.
  @huge "a" <> String.duplicate("\u0301", 100_000)

  defp entry_bytes(id),
    do: id |> IntentLog.for_treatment() |> Enum.map(&byte_size(Jason.encode!(&1.data)))

  test "a probe's detail is capped by bytes before the intent log and the treatment", %{
    patient: p
  } do
    {t, pid} = start(p)
    assert_receive {:sent, _apply}, 1_000

    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{
         treatment_id: t.id,
         step_index: 0,
         outcome: :OUTCOME_FAILED,
         detail: @huge
       }}
    )

    t = wait_state(t.id, "rolled_back")
    assert "step_failed" in events(t.id)
    assert Enum.all?(entry_bytes(t.id), &(&1 < 4_096))
    assert [%{"outcome" => "failed:" <> detail}] = t.steps
    assert byte_size(detail) <= 1024 and String.valid?(detail)
    assert byte_size(t.reason) <= 255
  end

  test "a probe's undo_ref is capped by bytes before the intent log and the treatment", %{
    patient: p
  } do
    {t, pid} = start(p)
    assert_receive {:sent, _apply}, 1_000

    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{
         treatment_id: t.id,
         step_index: 0,
         outcome: :OUTCOME_APPLIED,
         undo_ref: @huge
       }}
    )

    t = wait_state(t.id, "kept")
    assert "applied" in events(t.id)
    assert Enum.all?(entry_bytes(t.id), &(&1 < 4_096))
    assert [%{"undo_ref" => ref}] = t.steps
    assert byte_size(ref) <= 256 and String.valid?(ref)
  end

  # A TreatmentResult as a probe puts it on the wire, with enum values this
  # healer doesn't know: protobuf decodes them as integers.
  defp raw_result(t, step, outcome, reject_reason) do
    base =
      V1.TreatmentResult.encode(%V1.TreatmentResult{treatment_id: t.id, step_index: step})

    V1.TreatmentResult.decode(base <> <<24, outcome, 32, reject_reason>>)
  end

  test "an outcome or reject reason the healer doesn't know is a failure, never a crash", %{
    patient: p
  } do
    {t, pid} = start(p)
    assert_receive {:sent, _apply}, 1_000
    r = raw_result(t, 0, 99, 77)
    assert r.outcome == 99 and r.reject_reason == 77

    send(pid, {:treatment_result, "bound", r})

    t = wait_state(t.id, "rolled_back")
    assert [%{"outcome" => "unrecognized"}] = t.steps
    assert "step_failed" in events(t.id)
    assert :ok = IntentLog.verify()
  end

  test "a rejection with a reason the healer doesn't know is recorded, never a crash", %{
    patient: p
  } do
    {t, pid} = start(p)
    assert_receive {:sent, _apply}, 1_000
    # Outcome 3 is REJECTED; reason 77 is not one this healer knows.
    send(pid, {:treatment_result, "bound", raw_result(t, 0, 3, 77)})

    t = wait_state(t.id, "rolled_back")
    assert [%{"outcome" => "rejected:unrecognized"}] = t.steps
  end

  test "an unknown answer to an undo is a failed undo: the patient is frozen", %{patient: p} do
    step = %{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}

    t =
      Repo.insert!(%Treatment{
        patient: p,
        runbook: "late",
        level: 2,
        steps: [step, step],
        state: "approved",
        decision: "auto",
        session_id: "bound"
      })

    {:ok, pid} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})

    assert_receive {:sent, _}, 1_000

    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{
         treatment_id: t.id,
         step_index: 0,
         outcome: :OUTCOME_APPLIED,
         undo_ref: "ref"
       }}
    )

    # Step 1 fails: step 0 is undone, and the undo gets an outcome the healer
    # doesn't know.
    assert_receive {:sent, _}, 1_000

    send(
      pid,
      {:treatment_result, "bound",
       %V1.TreatmentResult{treatment_id: t.id, step_index: 1, outcome: :OUTCOME_FAILED}}
    )

    assert_receive {:sent, undo}, 1_000
    assert %{step_index: 1000, action: :ACTION_ROLLBACK} = step(undo)
    send(pid, {:treatment_result, "bound", raw_result(t, 1000, 99, 0)})

    t = wait_state(t.id, "rollback_failed")
    assert [%{"outcome" => "undo_failed"}, %{"outcome" => "failed"}] = t.steps
    assert "undo_failed" in events(t.id)
  end
end
