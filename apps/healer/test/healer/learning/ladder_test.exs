defmodule Healer.Learning.LadderTest do
  @moduledoc """
  Learning down the ladder, end to end over real gRPC: an operator's
  treatment, approved and kept, becomes a candidate; a human promotes it; the
  next identical incident is treated by the learned runbook, which still
  waits for approval; the Scribe reports both incidents.
  """
  use Healer.DataCase, async: false

  alias Healer.Healing
  alias Healer.Healing.{IntentEntry, IntentLog, Signer}
  alias Healer.Incidents
  alias Healer.Learning
  alias Healer.Learning.{Report, Runbook}
  alias Healer.TestRemedies

  @moduletag :capture_log
  @port 17_449

  setup %{patient: p} do
    start_supervised!(
      {GRPC.Server.Supervisor,
       servers: [Healer.ProbeLink.Server],
       port: @port,
       start_server: true,
       adapter_opts: [ip: {127, 0, 0, 1}]}
    )

    saved =
      for k <- [:healing, :triage, :learning, :runbooks], do: {k, Application.get_env(:healer, k)}

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(saved[:healing],
        enabled: true,
        settle_ms: 300,
        grace_ms: 0,
        step_timeout_ms: 3_000
      )
    )

    Application.put_env(:healer, :triage, Keyword.put(saved[:triage], :quiet_after_ms, 1_000))
    Application.put_env(:healer, :learning, Keyword.put(saved[:learning], :enabled, true))
    Application.put_env(:healer, :runbooks, [])

    on_exit(fn -> for {k, v} <- saved, do: Application.put_env(:healer, k, v) end)

    {:ok, _} = TestRemedies.start()
    %{patient: p}
  end

  defp connect(p) do
    key_file = Application.fetch_env!(:healer, :signing)[:key_file]

    start_supervised!(
      {HealProbe,
       patient: p,
       healer: "127.0.0.1:#{@port}",
       insecure_loopback: true,
       healer_keys: [Signer.public_file(key_file)],
       remedies: [TestRemedies.Bump],
       flush_ms: 20}
    )

    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) != [] end, 5_000)
  end

  defp crash(p) do
    {:ok, id} =
      Healer.Triage.ingest(
        signal(p, %{kind: :crash, source: "cache/prices", subject: "stale entries"}),
        "loopback:" <> p
      )

    id
  end

  defp treatment(p, states) do
    eventually(
      fn ->
        case Healing.treatments(p) do
          [%{state: s} | _] -> s in states
          [] -> false
        end
      end,
      8_000
    )

    hd(Healing.treatments(p))
  end

  defp closed(id), do: eventually(fn -> Incidents.get(id).status == "closed" end, 5_000)

  defp report(id) do
    eventually(
      fn ->
        Learning.Server.sync()
        Repo.get_by(Report, incident_id: id) != nil
      end,
      5_000
    )
  end

  test "a kept operator treatment becomes a candidate, a learned runbook, and heals the next one with approval",
       %{patient: p} do
    connect(p)
    first = crash(p)

    # No runbook: the healer does nothing on its own.
    Process.sleep(200)
    assert Healing.treatments(p) == []

    {:ok, t} = Healing.propose(first, [%{remedy: "bump", params: %{"by" => 1}}], by: "alice")
    assert t.state == "awaiting_approval" and t.decision == "approve"
    assert t.reason =~ "operator_proposed"
    assert t.origin == "operator" and t.proposed_by == "alice"
    assert TestRemedies.count() == 0

    approver!("alice")
    approver!("bob")
    approver!("carol")
    assert {:error, :self_approval} = Healing.approve(t.id, by: "alice")
    assert :ok = Healing.approve(t.id, by: "bob")
    assert %{state: "kept"} = treatment(p, ["kept", "rolled_back"])
    Learning.Server.sync()

    assert [c] = Learning.candidates()
    assert c.patient == p and c.kind == "crash" and c.source == "cache/prices"
    assert c.subject == "stale entries"
    assert c.steps == [%{"remedy" => "bump", "params" => %{"by" => 1}}]
    assert c.executor == "patient" and c.senders == ["patient"]
    assert c.evidence == [first] and c.kept_count == 1
    assert c.level == 2 and c.reversible

    # Nothing becomes a runbook without a human.
    assert Repo.all(Runbook) == []
    assert {:error, :invalid_by} = Learning.promote(c.id, [])
    assert {:ok, rb} = Learning.promote(c.id, by: "bob")
    assert rb.state == "assist" and rb.origin == "learned" and rb.promoted_by == "bob"

    closed(first)
    report(first)

    # The same failure again: a new incident, treated by the learned runbook,
    # which waits for a human although the gate alone would allow it.
    second = crash(p)
    assert second != first
    t2 = treatment(p, ["awaiting_approval"])
    assert t2.incident_id == second
    assert t2.runbook == rb.name and t2.origin == "runbook"
    assert t2.reason =~ "learned_assist"
    assert t2.advice =~ "same fingerprint) was healed and kept last time"
    assert TestRemedies.count() == 1

    assert :ok = Healing.approve(t2.id, by: "carol")
    assert %{state: "kept"} = treatment(p, ["kept", "rolled_back"])
    assert TestRemedies.count() == 2
    Learning.Server.sync()

    # A runbook's run goes to its record, not to a new candidate.
    assert Learning.candidates() == []
    assert [%{state: "promoted", decided_by: "bob"}] = Learning.candidates("promoted")
    learned = Enum.find(Learning.runbooks(), &(&1.name == rb.name))
    assert %{runs: 1, kept: 1, rolled_back: 0, success_rate: 1.0, last: ["kept"]} = learned

    closed(second)
    report(second)
    {:ok, md} = Learning.report(second)
    assert md =~ "Outcome: **kept**"
    assert md =~ "`carol`"
    assert md =~ "runbook `#{rb.name}`"
    assert md =~ "same fingerprint"
    {:ok, md1} = Learning.report(first)
    assert md1 =~ "operator `alice`"

    assert [%{incident_id: ^first, match: :fingerprint, outcome: "kept", score: 1.0}] =
             Learning.similar(second, 5) |> Enum.filter(&(&1.match == :fingerprint))

    events = Repo.all(IntentEntry) |> Enum.map(& &1.event)
    assert "candidate_recorded" in events and "runbook_promoted" in events
    assert :ok = IntentLog.verify()
  end

  test "a treatment that is rolled back never becomes a candidate", %{patient: p} do
    Application.put_env(
      :healer,
      :healing,
      Keyword.put(Application.fetch_env!(:healer, :healing), :settle_ms, 2_000)
    )

    connect(p)
    first = crash(p)
    {:ok, t} = Healing.propose(first, [%{remedy: "bump", params: %{}}], by: "alice")
    approver!("bob")
    :ok = Healing.approve(t.id, by: "bob")
    treatment(p, ["verifying"])
    crash(p)

    assert %{state: "rolled_back"} = treatment(p, ["rolled_back", "kept"])
    Learning.Server.sync()
    assert Learning.candidates() == []
  end
end
