defmodule Healer.Healing.EdgesTest do
  @moduledoc "The executor and orchestrator when things go wrong around them."
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Healing
  alias Healer.Healing.{Executor, IntentLog, Signer, Treatment}
  alias Healer.ProbeLink.Session
  alias Healer.TestRemedies
  alias HealProtocol.Convert
  alias Heals.V1

  @moduletag :capture_log

  setup do
    healing = Application.fetch_env!(:healer, :healing)

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(healing, step_timeout_ms: 300, settle_ms: 100, grace_ms: 0)
    )

    on_exit(fn -> Application.put_env(:healer, :healing, healing) end)
    approver!("operator")
    :ok
  end

  defp treatment(p, steps, state \\ "approved") do
    Repo.insert!(%Treatment{
      patient: p,
      runbook: "edge",
      # Not a runbook's: a runbook that isn't configured would void its approval.
      origin: "operator",
      level: 2,
      steps: steps,
      state: state,
      decision: "auto"
    })
  end

  defp wait_state(id, state) do
    eventually(fn -> Repo.get!(Treatment, id).state == state end, 3_000)
    Repo.get!(Treatment, id)
  end

  defp events(id), do: id |> IntentLog.for_treatment() |> Enum.map(& &1.event)

  test "a step no probe can take times out and the treatment rolls back", %{patient: p} do
    t = treatment(p, [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}])
    {:ok, _} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})

    t = wait_state(t.id, "rolled_back")
    assert [%{"outcome" => "not sent"}] = t.steps
    assert events(t.id) == ~w(apply_intent not_sent step_failed rollback_intent rolled_back)
  end

  defp executor(t) do
    eventually(fn -> Registry.lookup(Healer.TreatmentRegistry, t.id) != [] end)
    [{pid, _}] = Registry.lookup(Healer.TreatmentRegistry, t.id)
    pid
  end

  test "a result counts only from the session the treatment is bound to", %{patient: p} do
    t = treatment(p, [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}])
    t = t |> Ecto.Changeset.change(session_id: "bound") |> Repo.update!()
    {:ok, _} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})

    applied = %V1.TreatmentResult{
      treatment_id: t.id,
      step_index: 0,
      outcome: :OUTCOME_APPLIED
    }

    send(executor(t), {:treatment_result, "other", applied})
    t = wait_state(t.id, "rolled_back")
    assert [%{"outcome" => "not sent"}] = t.steps

    t2 = treatment(p, [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}])
    t2 = t2 |> Ecto.Changeset.change(session_id: "bound") |> Repo.update!()
    {:ok, _} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t2})
    send(executor(t2), {:treatment_result, "bound", %{applied | treatment_id: t2.id}})
    eventually(fn -> "applied" in events(t2.id) end, 3_000)
  end

  defp register_session(p, remedy) do
    {:ok, d} = HealCore.Remedy.descriptor(remedy)

    hello = %V1.Hello{
      probe_nonce: :crypto.strong_rand_bytes(16),
      patient: p,
      probe_kind: "fake",
      protocol_version: HealProtocol.version(),
      remedies: [Convert.descriptor_to_wire(d)]
    }

    {:cont, [%{body: {:welcome, w}}], s} =
      Session.handle(
        %V1.ProbeMessage{body: {:hello, hello}},
        Session.new()
      )

    {w.session_id, s}
  end

  test "at approval, a gone session is replaced only by one with the same offer", %{patient: p} do
    steps = [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}]

    waiting = fn ->
      treatment(p, steps, "awaiting_approval")
      |> Ecto.Changeset.change(session_id: "gone")
      |> Repo.update!()
    end

    {_, s} = register_session(p, TestRemedies.BumpHigh)
    degraded(p)
    t = waiting.()
    assert {:error, :probe_changed} = Healing.approve(t.id, by: "operator")
    assert %{state: "awaiting_approval", session_id: "gone"} = Repo.get!(Treatment, t.id)
    Session.close(s)

    {id, _} = register_session(p, TestRemedies.Bump)
    assert :ok = Healing.approve(t.id, by: "operator")
    assert %{session_id: ^id} = Repo.get!(Treatment, t.id)
    assert "rebound" in events(t.id)
  end

  defp degraded(p), do: {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash}))

  test "a patient's own treatments don't freeze or use up the operator probe's", %{patient: p} do
    link = Application.fetch_env!(:healer, :probe_link)
    on_exit(fn -> Application.put_env(:healer, :probe_link, link) end)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.put(link, :multi_patient_probes, %{"k8s" => :any})
    )

    {:ok, d} = HealCore.Remedy.descriptor(TestRemedies.Bump)

    hello = %V1.Hello{
      probe_nonce: :crypto.strong_rand_bytes(16),
      patient: p,
      probe_kind: "k8s",
      protocol_version: HealProtocol.version(),
      remedies: [Convert.descriptor_to_wire(d)]
    }

    {:cont, [%{body: {:welcome, w}}], _} =
      Session.handle(%V1.ProbeMessage{body: {:hello, hello}}, Session.new(nil, {:probe, "k8s"}))

    steps = [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}]
    # The failure as the operator probe reports it.
    {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash}), "probe:k8s")

    waiting = fn ->
      treatment(p, steps, "awaiting_approval")
      |> Ecto.Changeset.change(
        session_id: w.session_id,
        executor: "probe:k8s",
        senders: ["probe:k8s"],
        fingerprint: "fp-#{System.unique_integer()}"
      )
      |> Repo.update!()
    end

    # The app's own treatments: past its budget, and one interrupted.
    for _ <- 1..3, do: treatment(p, steps, "rolled_back")
    treatment(p, steps, "interrupted")

    t = waiting.()
    assert :ok = Healing.approve(t.id, by: "operator")
    # Its step goes nowhere (no stream): let it end, then mark it interrupted.
    eventually(fn -> Repo.reload!(t).state in ~w(rolled_back interrupted kept) end, 3_000)
    t |> Repo.reload!() |> Ecto.Changeset.change(state: "interrupted") |> Repo.update!()

    # The operator's own interrupted treatment does freeze it.
    t2 = waiting.()
    assert {:error, {:policy, :frozen}} = Healing.approve(t2.id, by: "operator")
  end

  test "a patient's own treatment in flight doesn't hold off the operator probe's",
       %{patient: p} do
    link = Application.fetch_env!(:healer, :probe_link)
    runbooks = Application.get_env(:healer, :runbooks)

    on_exit(fn ->
      Application.put_env(:healer, :probe_link, link)
      Application.put_env(:healer, :runbooks, runbooks)
    end)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.put(link, :multi_patient_probes, %{"k8s" => :any})
    )

    {:ok, d} = HealCore.Remedy.descriptor(TestRemedies.Bump)

    hello = %V1.Hello{
      probe_nonce: :crypto.strong_rand_bytes(16),
      patient: p,
      probe_kind: "k8s",
      protocol_version: HealProtocol.version(),
      remedies: [Convert.descriptor_to_wire(d)]
    }

    {:cont, [%{body: {:welcome, w}}], _} =
      Session.handle(%V1.ProbeMessage{body: {:hello, hello}}, Session.new(nil, {:probe, "k8s"}))

    steps = [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}]
    bump = [%{remedy: "bump", params: %{}}]
    # The failure as the app and the operator probe both report it.
    {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash}))
    {:ok, id} = Healer.Triage.ingest(signal(p, %{kind: :crash}), "probe:k8s")
    i = Repo.get!(Healer.Incidents.Incident, id)

    # The app's own runbook comes first; its treatment of the patient is in
    # flight (answering slowly).
    Application.put_env(:healer, :runbooks, [
      %{name: "own", patient: p, kind: "crash", steps: bump},
      %{name: "op", patient: p, kind: "crash", executor: "probe:k8s", steps: bump}
    ])

    own = treatment(p, steps, "applying")

    # A runbook of the operator probe is still considered and proposed.
    assert {:propose, _, %{name: "op"}} = Healing.evaluate(i)

    # A person's final approval of the operator probe's treatment starts it.
    op =
      treatment(p, steps, "awaiting_approval")
      |> Ecto.Changeset.change(
        session_id: w.session_id,
        executor: "probe:k8s",
        senders: ["probe:k8s"],
        fingerprint: "fp-#{System.unique_integer()}"
      )
      |> Repo.update!()

    assert :ok = Healing.approve(op.id, by: "operator")

    # The operator probe's in flight holds off everyone else: the app's own,
    # and a second outside treatment.
    op |> Repo.reload!() |> Ecto.Changeset.change(state: "applying") |> Repo.update!()
    own |> Ecto.Changeset.change(state: "kept") |> Repo.update!()
    assert Healing.evaluate(i) == :skip

    again =
      treatment(p, steps, "awaiting_approval")
      |> Ecto.Changeset.change(
        session_id: w.session_id,
        executor: "probe:k8s",
        senders: ["probe:k8s"],
        fingerprint: "fp-#{System.unique_integer()}"
      )
      |> Repo.update!()

    # Its approval is recorded and queued until the executor is free.
    assert :queued = Healing.approve(again.id, by: "operator")
  end

  test "approval runs the policy gate's checks again", %{patient: p} do
    steps = [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}]
    {id, _} = register_session(p, TestRemedies.Bump)

    waiting = fn ->
      treatment(p, steps, "awaiting_approval")
      |> Ecto.Changeset.change(session_id: id, fingerprint: "fp-#{System.unique_integer()}")
      |> Repo.update!()
    end

    # Healthy (no failure in the window): nothing to heal any more.
    t = waiting.()
    assert {:error, {:policy, :verdict_healthy}} = Healing.approve(t.id, by: "operator")
    assert %{state: "awaiting_approval"} = Repo.get!(Treatment, t.id)
    degraded(p)

    # Another treatment of the patient in flight: queued (see below), not refused.
    other = treatment(p, steps, "applying")
    busy = waiting.()
    assert :queued = Healing.approve(busy.id, by: "operator")
    :ok = Healing.deny(busy.id, by: "operator", reason: "not this one")
    other |> Ecto.Changeset.change(state: "kept") |> Repo.update!()

    # Frozen by a failed rollback.
    frozen = treatment(p, steps, "rollback_failed")
    assert {:error, {:policy, :frozen}} = Healing.approve(t.id, by: "operator")
    Repo.delete!(frozen)

    # Past the patient's budget (3 in the window: the kept one and two more).
    for _ <- 1..2, do: treatment(p, steps, "rolled_back")
    assert {:error, {:policy, :budget}} = Healing.approve(t.id, by: "operator")
    assert %{state: "awaiting_approval"} = Repo.get!(Treatment, t.id)
    refute "approved" in events(t.id)
  end

  describe "an approval while the executor is busy" do
    setup %{patient: p} do
      approvals = Application.get_env(:healer, :approvals, [])
      on_exit(fn -> Application.put_env(:healer, :approvals, approvals) end)
      approver!("bob")
      {id, _} = register_session(p, TestRemedies.Bump)
      steps = [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}]

      waiting = fn ->
        treatment(p, steps, "awaiting_approval")
        |> Ecto.Changeset.change(session_id: id, fingerprint: "fp-#{System.unique_integer()}")
        |> Repo.update!()
      end

      degraded(p)
      %{waiting: waiting, other: treatment(p, steps, "verifying"), approvals: approvals}
    end

    defp request(t), do: Healer.Approvals.for_treatment(t.id)

    test "is queued, and the treatment starts once the other one finishes", %{
      waiting: waiting,
      other: other
    } do
      t = waiting.()
      assert :queued = Healing.approve(t.id, by: "operator")
      assert "approval_queued" in events(t.id)
      refute "approved" in events(t.id)
      assert %{state: "awaiting_approval"} = Repo.get!(Treatment, t.id)
      assert %{state: "pending"} = request(t)

      # Another approver is told it is queued; nothing more is recorded.
      assert :queued = Healing.approve(t.id, by: "bob")
      assert Enum.count(events(t.id), &(&1 == "approval")) == 1

      # The other treatment ends: this one starts, approved by its approver.
      Healing.set_state!(other, "kept")
      eventually(fn -> "approved" in events(t.id) end, 3_000)
      assert %{state: "approved"} = request(t)
      assert Repo.get!(Treatment, t.id).state != "awaiting_approval"
      [approved] = t.id |> IntentLog.for_treatment() |> Enum.filter(&(&1.event == "approved"))
      assert approved.data["approvers"] == ["operator"]
    end

    test "the queue is bounded per patient", %{waiting: waiting, approvals: approvals} do
      Application.put_env(:healer, :approvals, Keyword.put(approvals, :max_queued_per_patient, 1))
      first = waiting.()
      second = waiting.()
      assert :queued = Healing.approve(first.id, by: "operator")
      assert {:error, :queue_full} = Healing.approve(second.id, by: "operator")
      refute "approval" in events(second.id)
      assert %{state: "pending"} = request(second)
    end

    test "the gate's checks run again at start: a refusal voids it, an expiry expires it", %{
      waiting: waiting,
      other: other
    } do
      refused = waiting.()
      late = waiting.()
      assert :queued = Healing.approve(refused.id, by: "operator")
      assert :queued = Healing.approve(late.id, by: "bob")

      Repo.update_all(
        from(r in Healer.Approvals.Request, where: r.treatment_id == ^late.id),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -1, :second)]
      )

      :ok = Healing.kill_switch(true, by: "operator")
      on_exit(fn -> Healing.kill_switch(false, by: "operator") end)
      Healing.set_state!(other, "kept")

      eventually(fn -> Repo.get!(Treatment, refused.id).state == "void" end, 3_000)
      assert Repo.get!(Treatment, refused.id).reason =~ "gate refused at start: kill_switch"
      assert %{state: "void"} = request(refused)
      refute "approved" in events(refused.id)

      eventually(fn -> Repo.get!(Treatment, late.id).state == "expired" end, 3_000)
      assert "approval_expired" in events(late.id)
      :ok = Healing.kill_switch(false, by: "operator")
    end

    test "a drain while the executor is still busy leaves it queued", %{
      waiting: waiting,
      other: other
    } do
      t = waiting.()
      assert :queued = Healing.approve(t.id, by: "operator")

      # Some treatment finished, but the other one still holds the executor.
      :telemetry.execute([:healer, :treatment, :finished], %{}, %{treatment: other})
      Healing.sync()
      assert %{state: "pending"} = request(t)
      assert %{state: "awaiting_approval"} = Repo.get!(Treatment, t.id)
      refute "approved" in events(t.id)
    end

    test "a queued request whose steps changed is void", %{waiting: waiting, other: other} do
      t = waiting.()
      assert :queued = Healing.approve(t.id, by: "operator")

      t
      |> Ecto.Changeset.change(
        steps: [%{"remedy" => "bump", "params" => %{"n" => 2}, "reversibility" => "reversible"}]
      )
      |> Repo.update!()

      Healing.set_state!(other, "kept")
      eventually(fn -> Repo.get!(Treatment, t.id).state == "void" end, 3_000)
      assert %{state: "void"} = request(t)
      refute "approved" in events(t.id)
    end

    test "a queued request may still be denied", %{waiting: waiting, other: other} do
      t = waiting.()
      assert :queued = Healing.approve(t.id, by: "operator")
      :ok = Healing.deny(t.id, by: "bob", reason: "changed my mind")
      Healing.set_state!(other, "kept")
      Healing.sync()
      assert %{state: "denied"} = Repo.get!(Treatment, t.id)
      refute "approved" in events(t.id)
    end
  end

  test "the gate's verdict trusts the runbook's senders and executor only", %{patient: p} do
    steps = [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}]
    {id, _} = register_session(p, TestRemedies.Bump)

    t =
      treatment(p, steps, "awaiting_approval")
      |> Ecto.Changeset.change(session_id: id, executor: "patient", senders: ["patient"])
      |> Repo.update!()

    # A crash from a sender the treatment leaves out (an ingest token).
    {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash}), "ingest:token-1")
    assert {:error, {:policy, :verdict_healthy}} = Healing.approve(t.id, by: "operator")

    degraded(p)
    assert :ok = Healing.approve(t.id, by: "operator")
  end

  test "the flapping budget is the patient's own, whatever another patient's fingerprints", %{
    patient: p
  } do
    steps = [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}]
    {id, _} = register_session(p, TestRemedies.Bump)
    fp = "fp-#{System.unique_integer()}"

    with_fp = fn patient, state ->
      treatment(patient, steps, state)
      |> Ecto.Changeset.change(session_id: id, fingerprint: fp)
      |> Repo.update!()
    end

    t = with_fp.(p, "awaiting_approval")
    degraded(p)

    # The patient's own treatments with the fingerprint count (per_fingerprint is 2).
    own = for _ <- 1..2, do: with_fp.(p, "kept")
    assert {:error, {:policy, :flapping}} = Healing.approve(t.id, by: "operator")
    Enum.each(own, &Repo.delete!/1)

    # Another patient's don't.
    for _ <- 1..2, do: with_fp.(p <> "-other", "kept")
    assert :ok = Healing.approve(t.id, by: "operator")
  end

  # Seen on a pilot: rollbacks heal-k8s refused during an outage (nothing
  # changed) held off the right rollback minutes later as flapping.
  test "a treatment whose every step the probe refused uses no budget", %{patient: p} do
    steps = [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}]
    refused = [Map.put(hd(steps), "outcome", "rejected:invalid_params: not rolled back")]
    {id, _} = register_session(p, TestRemedies.Bump)
    fp = "fp-#{System.unique_integer()}"

    with_fp = fn steps, state ->
      treatment(p, steps, state)
      |> Ecto.Changeset.change(session_id: id, fingerprint: fp)
      |> Repo.update!()
    end

    t = with_fp.(steps, "awaiting_approval")
    degraded(p)

    # A step that was applied, then undone, counts (per_fingerprint is 2).
    applied = [Map.put(hd(steps), "outcome", "rolled_back")]
    undone = for _ <- 1..2, do: with_fp.(applied, "rolled_back")
    assert {:error, {:policy, :flapping}} = Healing.approve(t.id, by: "operator")
    Enum.each(undone, &Repo.delete!/1)

    # Refused at admission: nothing changed, no budget used.
    for _ <- 1..3, do: with_fp.(refused, "rolled_back")
    assert :ok = Healing.approve(t.id, by: "operator")
  end

  test "an executor that crashes leaves the treatment interrupted", %{patient: p} do
    # A remedy name that isn't a string can't be put on the wire: the executor crashes mid-step.
    t = treatment(p, [%{"remedy" => 42, "params" => %{}, "reversibility" => "reversible"}])

    {:ok, _} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})

    t = wait_state(t.id, "interrupted")
    assert t.reason == "executor crashed"
    assert "interrupted" in events(t.id)
  end

  test "treatments left mid-flight by a previous run are interrupted at startup", %{patient: p} do
    t = treatment(p, [%{"remedy" => "bump", "params" => %{}}], "applying")
    ref = Process.monitor(Process.whereis(Healing))
    GenServer.stop(Healing)
    assert_receive {:DOWN, ^ref, _, _, _}
    eventually(fn -> is_pid(Process.whereis(Healing)) end)
    # The name is registered before init runs; a call waits for init to finish.
    _ = :sys.get_state(Healing)

    assert %{state: "interrupted"} = Repo.get!(Treatment, t.id)

    assert [%{data: %{"was" => "applying", "reason" => "healer_restarted"}}] =
             Enum.filter(IntentLog.for_treatment(t.id), &(&1.event == "interrupted"))
  end

  test "approving something that isn't waiting", %{patient: p} do
    assert {:error, :not_found} = Healing.approve(Ecto.UUID.generate(), by: "operator")
    t = treatment(p, [%{"remedy" => "bump", "params" => %{}}], "kept")
    assert {:error, {:not_awaiting, "kept"}} = Healing.approve(t.id, by: "operator")
  end

  test "without a signing key the healer can't sign" do
    signing = Application.fetch_env!(:healer, :signing)

    try do
      Application.put_env(:healer, :signing, key_file: nil)
      assert :ok = Signer.load()
      refute Signer.ready?()
      assert {:error, :no_signing_key} = Signer.sign(%V1.TreatmentStep{})
    after
      Application.put_env(:healer, :signing, signing)
      :ok = Signer.load()
    end

    assert Signer.ready?()
    assert Signer.public_file("/k/healer.key.json") == "/k/healer.pub.json"
  end
end
