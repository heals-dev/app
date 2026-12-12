defmodule Healer.HealingTest do
  @moduledoc """
  End to end over real gRPC: an incident, a runbook, the policy gate, signed
  steps run by a real probe, the settle window, and rollback.
  """
  use Healer.DataCase, async: false

  alias Healer.Healing
  alias Healer.Healing.{IntentLog, Signer}
  alias Healer.ProbeLink.Session
  alias Healer.TestRemedies
  alias HealProtocol.Convert
  alias Heals.V1

  @moduletag :capture_log
  @port 17_445

  setup %{patient: p} do
    start_supervised!(
      {GRPC.Server.Supervisor,
       servers: [Healer.ProbeLink.Server],
       port: @port,
       start_server: true,
       adapter_opts: [ip: {127, 0, 0, 1}]}
    )

    healing = Application.fetch_env!(:healer, :healing)
    runbooks = Application.get_env(:healer, :runbooks)

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(healing, enabled: true, settle_ms: 400, grace_ms: 0, step_timeout_ms: 3_000)
    )

    on_exit(fn ->
      Application.put_env(:healer, :healing, healing)
      Application.put_env(:healer, :runbooks, runbooks)
    end)

    {:ok, _} = TestRemedies.start()
    %{patient: p}
  end

  # Tests that act during the settle window need it wide enough to see
  # "verifying" reliably, even on a busy machine.
  defp settle(ms) do
    Application.put_env(
      :healer,
      :healing,
      Keyword.put(Application.fetch_env!(:healer, :healing), :settle_ms, ms)
    )
  end

  defp runbook(patient, steps, source \\ "e2e") do
    Application.put_env(:healer, :runbooks, [
      %{name: "test/#{source}", patient: patient, kind: "crash", source: source, steps: steps}
    ])
  end

  defp connect(p) do
    key_file = Application.fetch_env!(:healer, :signing)[:key_file]

    start_supervised!(
      {HealProbe,
       patient: p,
       healer: "127.0.0.1:#{@port}",
       insecure_loopback: true,
       healer_keys: [Signer.public_file(key_file)],
       remedies: [TestRemedies.Bump, TestRemedies.Picky, TestRemedies.Risky],
       flush_ms: 20}
    )

    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) != [] end, 5_000)
  end

  defp crash(p, source \\ "e2e"),
    do: {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash, source: source}))

  defp treatment(p, states) do
    eventually(
      fn ->
        case Healing.treatments(p) do
          [%{state: state} | _] -> state in states
          [] -> false
        end
      end,
      8_000
    )

    hd(Healing.treatments(p))
  end

  defp events(t), do: t.id |> IntentLog.for_treatment() |> Enum.map(& &1.event)

  # Another session of the patient, registered from the test process (no stream).
  defp fake_session(p, remedy, identity \\ :none) do
    {:ok, d} = HealCore.Remedy.descriptor(remedy)

    hello = %V1.Hello{
      probe_nonce: :crypto.strong_rand_bytes(16),
      patient: p,
      probe_kind: "fake",
      protocol_version: HealProtocol.version(),
      remedies: [Convert.descriptor_to_wire(d)]
    }

    {:cont, [%{body: {:welcome, w}}], _s} =
      Session.handle(
        %V1.ProbeMessage{body: {:hello, hello}},
        Session.new(nil, identity)
      )

    w.session_id
  end

  defp session_ids(p),
    do: Registry.lookup(Healer.SessionRegistry, p) |> Enum.map(fn {_, m} -> m.session_id end)

  test "the policy decides on the descriptors of the session that runs the step", %{patient: p} do
    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}])
    connect(p)
    [real] = session_ids(p)
    # A later session claims the same remedy at level 4: it neither decides nor runs.
    fake = fake_session(p, TestRemedies.BumpHigh)
    crash(p)

    t = treatment(p, ["kept"])
    assert t.session_id == real and t.session_id != fake
    assert t.level == 2 and t.decision == "auto"
    assert [%{"reversibility" => "reversible", "outcome" => "applied"}] = t.steps
    assert TestRemedies.count() == 1
  end

  test "on a plaintext link without insecure_loopback_act, a treatment is only suggested",
       %{patient: p} do
    link = Application.fetch_env!(:healer, :probe_link)
    Application.put_env(:healer, :probe_link, Keyword.put(link, :insecure_loopback_act, false))
    on_exit(fn -> Application.put_env(:healer, :probe_link, link) end)

    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}])
    connect(p)
    crash(p)

    t = treatment(p, ["suggested"])
    assert t.reason =~ "plaintext_link"
    assert TestRemedies.count() == 0
  end

  test "a step is never rerouted to another session of the patient", %{patient: p} do
    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}])
    # The oldest session offering the remedy gets the treatment; it has no stream.
    fake = fake_session(p, TestRemedies.Bump)
    connect(p)
    crash(p)

    t = treatment(p, ["rolled_back"])
    assert t.session_id == fake
    assert "not_sent" in events(t)
    assert TestRemedies.count() == 0
  end

  test "an operator's runbook binds only to the operator's session, and only its signals trigger it",
       %{patient: p} do
    link = Application.fetch_env!(:healer, :probe_link)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.put(link, :multi_patient_probes, %{"k8s" => [p]})
    )

    on_exit(fn -> Application.put_env(:healer, :probe_link, link) end)

    Application.put_env(:healer, :runbooks, [
      %{
        name: "test/operator",
        patient: p,
        kind: "crash",
        source: "deployment/x",
        executor: :probe,
        steps: [%{remedy: "bump", params: %{"by" => 1}}]
      }
    ])

    # The patient's own probe, by its certificate, offers the operator's
    # remedy and connected first; the operator connects later.
    _app = fake_session(p, TestRemedies.Bump, {:patient, p})
    operator = fake_session(p, TestRemedies.Bump, {:probe, "k8s"})

    # The patient's probe reports the crash: no runbook matches.
    {:ok, _} =
      Healer.Triage.ingest(signal(p, %{kind: :crash, source: "deployment/x"}), "patient:" <> p)

    Process.sleep(300)
    assert Healing.treatments(p) == []

    # The operator reports it: the treatment goes to the operator's session.
    {:ok, _} =
      Healer.Triage.ingest(
        signal(p, %{id: "op-1", kind: :crash, source: "deployment/x"}),
        "probe:k8s"
      )

    # It has no stream: the step isn't sent, and the treatment ends there.
    t = treatment(p, ["rolled_back"])
    assert t.session_id == operator
    assert t.executor == "probe"
  end

  test "the app's own treatments of a problem don't hold off the operator's: cooldown and flapping are per executor",
       %{patient: p} do
    link = Application.fetch_env!(:healer, :probe_link)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.put(link, :multi_patient_probes, %{"k8s" => [p]})
    )

    on_exit(fn -> Application.put_env(:healer, :probe_link, link) end)

    rb = fn name, executor ->
      %{
        name: name,
        patient: p,
        kind: "crash",
        source: "deployment/x",
        executor: executor,
        steps: [%{remedy: "bump", params: %{"by" => 1}}]
      }
    end

    Application.put_env(:healer, :runbooks, [rb.("test/op", :probe), rb.("test/app", :patient)])
    _app = fake_session(p, TestRemedies.Bump, {:patient, p})
    operator = fake_session(p, TestRemedies.Bump, {:probe, "k8s"})

    # The app reports first; its runbook's treatment ends (no stream).
    {:ok, _} =
      Healer.Triage.ingest(signal(p, %{kind: :crash, source: "deployment/x"}), "patient:" <> p)

    app = treatment(p, ["rolled_back"])
    assert app.executor == "patient"

    # Two acted treatments of the app for this problem: its flapping budget.
    Repo.insert!(%{app | id: nil, state: "rolled_back"})

    # The operator reports the same problem: its runbook still acts.
    {:ok, _} =
      Healer.Triage.ingest(
        signal(p, %{id: "op-1", kind: :crash, source: "deployment/x"}),
        "probe:k8s"
      )

    eventually(fn -> Enum.any?(Healing.treatments(p), &(&1.executor == "probe")) end, 5_000)
    op = Enum.find(Healing.treatments(p), &(&1.executor == "probe"))
    assert op.session_id == operator
    assert op.decision == "auto", op.reason
  end

  test "the app's treatment waiting for approval doesn't hold off the operator's runbook",
       %{patient: p} do
    link = Application.fetch_env!(:healer, :probe_link)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.put(link, :multi_patient_probes, %{"k8s" => [p]})
    )

    on_exit(fn -> Application.put_env(:healer, :probe_link, link) end)

    rb = fn name, executor, remedy ->
      %{
        name: name,
        patient: p,
        kind: "crash",
        source: "deployment/x",
        executor: executor,
        steps: [%{remedy: remedy, params: %{}}]
      }
    end

    # The app's runbook first: it matches whenever the app sent a signal.
    Application.put_env(:healer, :runbooks, [
      rb.("test/app", :patient, "risky"),
      rb.("test/op", :probe, "bump")
    ])

    _app = fake_session(p, TestRemedies.Risky, {:patient, p})
    operator = fake_session(p, TestRemedies.Bump, {:probe, "k8s"})

    # The app reports; its level 3 treatment waits for people.
    {:ok, _} =
      Healer.Triage.ingest(signal(p, %{kind: :crash, source: "deployment/x"}), "patient:" <> p)

    app = treatment(p, ["awaiting_approval"])
    assert app.executor == "patient"

    # The operator reports the same problem: its runbook still acts.
    {:ok, _} =
      Healer.Triage.ingest(
        signal(p, %{id: "op-1", kind: :crash, source: "deployment/x"}),
        "probe:k8s"
      )

    eventually(fn -> Enum.any?(Healing.treatments(p), &(&1.executor == "probe")) end, 5_000)
    op = Enum.find(Healing.treatments(p), &(&1.executor == "probe"))
    assert op.session_id == operator
    assert op.runbook == "test/op"
    assert %{state: "awaiting_approval"} = Repo.get!(Healer.Healing.Treatment, app.id)
  end

  test "a degraded patient is treated, verified healthy, and the treatment is kept", %{patient: p} do
    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}])
    connect(p)
    crash(p)

    t = treatment(p, ["kept"])
    assert t.decision == "auto"
    assert [%{"remedy" => "bump", "outcome" => "applied", "undo_ref" => ref}] = t.steps
    assert byte_size(ref) == 32
    assert TestRemedies.count() == 1
    assert events(t) == ~w(proposed apply_intent applied verifying kept)
    assert :ok = IntentLog.verify()
  end

  test "a patient that fails again during the settle window is rolled back", %{patient: p} do
    settle(2_000)
    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}, %{remedy: "bump", params: %{"by" => 2}}])
    connect(p)
    crash(p)

    treatment(p, ["verifying"])
    assert TestRemedies.count() == 3
    crash(p)

    t = treatment(p, ["rolled_back"])
    assert TestRemedies.count() == 0
    assert Enum.map(t.steps, & &1["outcome"]) == ["rolled_back", "rolled_back"]
    assert "not_healthy" in events(t)
    assert Enum.count(events(t), &(&1 == "undone")) == 2
  end

  test "a containment step is not undone when the patient fails during the settle window",
       %{patient: p} do
    settle(2_000)

    Application.put_env(
      :healer,
      :healing,
      Keyword.put(Application.fetch_env!(:healer, :healing), :containment_remedies, ["bump"])
    )

    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}])
    connect(p)
    crash(p)

    treatment(p, ["verifying"])
    crash(p)

    t = treatment(p, ["kept"])
    assert TestRemedies.count() == 1
    assert "contained" in events(t)
    refute "rollback_intent" in events(t)
    assert t.reason =~ "containment kept"
  end

  defp contain(remedies) do
    Application.put_env(
      :healer,
      :healing,
      Keyword.put(Application.fetch_env!(:healer, :healing), :containment_remedies, remedies)
    )
  end

  test "a later step refused doesn't lift an applied containment step", %{patient: p} do
    contain(["bump"])
    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}, %{remedy: "picky", params: %{}}])
    connect(p)
    crash(p)

    t = treatment(p, ["kept", "rolled_back"])
    assert t.state == "kept"
    assert t.reason =~ "containment kept (step 1 rejected"
    assert t.reason =~ "only a person lifts it"
    assert [%{"outcome" => "applied"}, %{"outcome" => "rejected:invalid_params"}] = t.steps
    assert TestRemedies.count() == 1
    assert "containment_kept" in events(t)
    refute "undone" in events(t)
  end

  test "the kill switch between steps doesn't lift an applied containment step",
       %{patient: p} do
    contain(["bump"])
    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}, %{remedy: "picky", params: %{}}])
    connect(p)
    TestRemedies.on_bump(fn -> :ok = Healing.kill_switch(true, by: "boss") end)
    crash(p)

    t = treatment(p, ["kept", "rolled_back"])
    assert t.state == "kept"
    assert t.reason =~ "containment kept (kill switch on before step 1)"
    assert TestRemedies.count() == 1
    assert "stopped_by_kill_switch" in events(t)
    assert "containment_kept" in events(t)
  end

  test "a failure from a principal the runbook's senders leave out doesn't undo the treatment",
       %{patient: p} do
    settle(2_000)
    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}])
    connect(p)
    crash(p)

    treatment(p, ["verifying"])
    # An ingest token may report for the patient, but the runbook (senders:
    # its executor, the patient's own probe) doesn't count it.
    {:ok, _} =
      Healer.Triage.ingest(signal(p, %{id: "other-1", kind: :crash, source: "e2e"}), "ingest:t")

    t = treatment(p, ["kept", "rolled_back"])
    assert t.state == "kept"
    assert t.senders == ["patient"]
    assert TestRemedies.count() == 1
  end

  test "a step the probe refuses rolls back the steps before it", %{patient: p} do
    runbook(p, [%{remedy: "bump", params: %{}}, %{remedy: "picky", params: %{}}])
    connect(p)
    crash(p)

    t = treatment(p, ["rolled_back"])
    assert [%{"outcome" => "rolled_back"}, %{"outcome" => "rejected:invalid_params"}] = t.steps
    assert TestRemedies.count() == 0
    assert "step_failed" in events(t)
  end

  test "a level 3 treatment waits for approval in assist mode", %{patient: p} do
    runbook(p, [%{remedy: "risky", params: %{}}])
    connect(p)
    crash(p)

    t = treatment(p, ["awaiting_approval"])
    assert t.decision == "approve"
    assert TestRemedies.count() == 0

    approver!("operator")
    assert :ok = Healing.approve(t.id, by: "operator")
    assert {:error, {:not_awaiting, _}} = Healing.approve(t.id, by: "operator")
    assert %{state: "kept"} = treatment(p, ["kept"])
    assert TestRemedies.count() == 1
  end

  test "while the kill switch is on, the final approval starts nothing", %{patient: p} do
    runbook(p, [%{remedy: "risky", params: %{}}])
    connect(p)
    crash(p)

    t = treatment(p, ["awaiting_approval"])
    approver!("operator")
    :ok = Healing.kill_switch(true, by: "boss")

    assert {:error, {:policy, :kill_switch}} = Healing.approve(t.id, by: "operator")
    assert "approval_refused" in events(t)
    assert %{state: "awaiting_approval"} = Repo.get!(Healer.Healing.Treatment, t.id)
    Process.sleep(100)
    assert TestRemedies.count() == 0

    :ok = Healing.kill_switch(false, by: "boss")
    assert :ok = Healing.approve(t.id, by: "operator")
    assert %{state: "kept"} = treatment(p, ["kept"])
  end

  test "the kill switch stops a treatment in flight before its next step", %{patient: p} do
    runbook(p, [%{remedy: "bump", params: %{"by" => 1}}, %{remedy: "bump", params: %{"by" => 2}}])
    connect(p)
    TestRemedies.on_bump(fn -> :ok = Healing.kill_switch(true, by: "boss") end)
    crash(p)

    t = treatment(p, ["rolled_back", "kept"])
    assert t.state == "rolled_back"
    assert [%{"outcome" => "rolled_back"}, step2] = t.steps
    refute step2["outcome"]
    assert TestRemedies.count() == 0
    assert "stopped_by_kill_switch" in events(t)
    assert Enum.count(events(t), &(&1 == "apply_intent")) == 1
  end

  test "without a connected probe the verdict is unknown and nothing is done", %{patient: p} do
    runbook(p, [%{remedy: "bump", params: %{}}])
    crash(p)

    t = treatment(p, ["denied"])
    assert t.reason =~ "verdict_unknown"
    assert events(t) == ["proposed"]
  end

  test "a rollback that fails freezes the patient", %{patient: p} do
    settle(2_000)
    runbook(p, [%{remedy: "bump", params: %{}}])
    connect(p)
    TestRemedies.fail_undo()
    crash(p)

    treatment(p, ["verifying"])
    crash(p)
    assert %{state: "rollback_failed"} = treatment(p, ["rollback_failed"])

    runbook(p, [%{remedy: "bump", params: %{}}], "e2e-2")
    crash(p, "e2e-2")
    # A treatment is stored void until the intent log takes its proposal.
    eventually(
      fn ->
        match?([%{state: s}, _] when s != "void", Healing.treatments(p))
      end,
      5_000
    )

    assert [%{state: "denied", reason: reason} | _] = Healing.treatments(p)
    assert reason =~ "frozen"
  end
end
