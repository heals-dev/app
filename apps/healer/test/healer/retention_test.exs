defmodule Healer.RetentionTest do
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Incidents.SignalEvent
  alias Healer.{Retention, Triage}

  @moduletag :capture_log

  setup do
    cfg = Application.get_env(:healer, :retention, [])
    on_exit(fn -> Application.put_env(:healer, :retention, cfg) end)
    %{cfg: cfg}
  end

  defp count(p), do: Repo.aggregate(from(e in SignalEvent, where: e.patient == ^p), :count)

  test "signals older than max_age_days are deleted; newer ones and their incident stay", %{
    patient: p
  } do
    {:ok, id} = Triage.ingest(signal(p, %{id: "old"}))
    {:ok, ^id} = Triage.ingest(signal(p, %{id: "new"}))
    old = DateTime.add(DateTime.utc_now(), -31 * 86_400, :second)
    Repo.update_all(from(e in SignalEvent, where: e.signal_id == "old"), set: [received_at: old])
    log_rows = Repo.aggregate("intent_log", :count)

    assert Retention.prune() == 1
    assert [%{signal_id: "new"}] = Repo.all(from e in SignalEvent, where: e.patient == ^p)
    assert Healer.Incidents.get(id).signal_count == 2
    assert Repo.aggregate("intent_log", :count) == log_rows
  end

  test "a patient keeps at most max_rows_per_patient signals, its newest", %{
    patient: p,
    cfg: cfg
  } do
    Application.put_env(
      :healer,
      :retention,
      Keyword.merge(cfg, max_rows_per_patient: 3, batch: 2)
    )

    for i <- 1..7, do: {:ok, _} = Triage.ingest(signal(p, %{id: "s#{i}"}))
    {:ok, _} = Triage.ingest(signal(p <> "-other", %{id: "o"}))

    assert Retention.prune() == 4
    assert count(p) == 3

    kept = Repo.all(from e in SignalEvent, where: e.patient == ^p, select: e.signal_id)
    assert Enum.sort(kept) == ["s5", "s6", "s7"]
    assert count(p <> "-other") == 1
  end

  test "past the patient's bound, the sender with the most rows gives them up first", %{
    patient: p,
    cfg: cfg
  } do
    Application.put_env(:healer, :retention, Keyword.merge(cfg, max_rows_per_patient: 4))

    # The operator probe's evidence first, then a flood from another sender.
    for i <- 1..2, do: {:ok, _} = Triage.ingest(signal(p, %{id: "k#{i}"}), "probe:k8s")
    for i <- 1..6, do: {:ok, _} = Triage.ingest(signal(p, %{id: "f#{i}"}), "ingest:flood")

    assert Retention.prune() == 4
    kept = Repo.all(from e in SignalEvent, where: e.patient == ^p, select: e.signal_id)
    assert Enum.sort(kept) == ["f5", "f6", "k1", "k2"]
  end

  test "a sender keeps at most max_rows_per_sender for all its patients", %{
    patient: p,
    cfg: cfg
  } do
    Application.put_env(:healer, :retention, Keyword.merge(cfg, max_rows_per_sender: 3))

    # Spread over more made-up patients than the bound: none gets a row.
    for i <- 1..5,
        do: {:ok, _} = Triage.ingest(signal("#{p}-#{i}", %{id: "s#{i}"}), "ingest:spread")

    {:ok, _} = Triage.ingest(signal(p, %{id: "other"}), "probe:k8s")

    assert Retention.prune() == 5
    assert Repo.all(from e in SignalEvent, where: e.sender == "ingest:spread") == []
    assert count(p) == 1
  end

  test "past a sender's bound, its patient with the most rows gives them up first", %{
    patient: p,
    cfg: cfg
  } do
    Application.put_env(:healer, :retention, Keyword.merge(cfg, max_rows_per_sender: 4))

    # Behind one collector's token: the other patient's signals first, then
    # one patient's flood.
    other = p <> "-other"
    for i <- 1..2, do: {:ok, _} = Triage.ingest(signal(other, %{id: "o#{i}"}), "ingest:shared")
    for i <- 1..6, do: {:ok, _} = Triage.ingest(signal(p, %{id: "f#{i}"}), "ingest:shared")

    assert Retention.prune() == 4

    kept =
      Repo.all(from e in SignalEvent, where: e.sender == "ingest:shared", select: e.signal_id)

    assert Enum.sort(kept) == ["f5", "f6", "o1", "o2"]
  end

  test "one bound that fails doesn't skip the others", %{patient: p, cfg: cfg} do
    import ExUnit.CaptureLog

    # The per-patient bound can't run (its query can't be built); the
    # per-sender bound after it still does.
    Application.put_env(
      :healer,
      :retention,
      Keyword.merge(cfg, max_rows_per_patient: :bad, max_rows_per_sender: 3)
    )

    for i <- 1..5,
        do: {:ok, _} = Triage.ingest(signal("#{p}-1", %{id: "s#{i}"}), "ingest:spread")

    log = capture_log(fn -> assert Retention.prune() == 2 end)
    assert log =~ "pruning (by_count) failed"

    kept =
      Repo.all(from e in SignalEvent, where: e.sender == "ingest:spread", select: e.signal_id)

    assert Enum.sort(kept) == ["s3", "s4", "s5"]
  end

  test "the per-sender bound reads an index" do
    assert %{num_rows: 1} =
             Repo.query!(
               "SELECT 1 FROM pg_indexes WHERE tablename = 'signal_events' AND indexdef LIKE '%(sender, received_at, id)%'"
             )
  end

  test "closed incidents no treatment refers to go after max_age_days", %{patient: p} do
    {:ok, untreated} = Triage.ingest(signal(p, %{source: "a"}))
    {:ok, treated} = Triage.ingest(signal(p, %{source: "b"}))
    {:ok, open} = Triage.ingest(signal(p, %{source: "c"}))
    old = DateTime.add(DateTime.utc_now(), -31 * 86_400, :second)

    Repo.update_all(
      from(i in Healer.Incidents.Incident, where: i.id in ^[untreated, treated]),
      set: [status: "closed", closed_at: old]
    )

    Repo.insert!(%Healer.Healing.Treatment{
      patient: p,
      incident_id: treated,
      runbook: "r",
      level: 1,
      steps: [],
      state: "kept",
      decision: "auto"
    })

    Retention.prune()
    refute Healer.Incidents.get(untreated)
    assert Healer.Incidents.get(treated)
    assert Healer.Incidents.get(open)
  end

  defp closed_incidents(p, sources, principal \\ nil, ago \\ 100) do
    for {src, n} <- Enum.with_index(sources) do
      {:ok, id} = Triage.ingest(signal(p, %{source: src}), principal)
      at = DateTime.add(DateTime.utc_now(), n - ago, :second)

      Repo.update_all(from(i in Healer.Incidents.Incident, where: i.id == ^id),
        set: [status: "closed", closed_at: at, first_seen_at: at]
      )

      id
    end
  end

  defp sources(p) do
    Repo.all(from i in Healer.Incidents.Incident, where: i.patient == ^p, select: i.source)
    |> Enum.sort()
  end

  test "a patient keeps at most max_closed_incidents_per_patient closed untreated incidents",
       %{patient: p, cfg: cfg} do
    Application.put_env(
      :healer,
      :retention,
      Keyword.merge(cfg, max_closed_incidents_per_patient: 2, batch: 1)
    )

    [a, _, _, _] = closed_incidents(p, ~w(a b c d))
    closed_incidents(p <> "-other", ~w(x y))
    {:ok, _open} = Triage.ingest(signal(p, %{source: "open"}))

    # The oldest, treated, stays and counts for nothing.
    Repo.insert!(%Healer.Healing.Treatment{
      patient: p,
      incident_id: a,
      runbook: "r",
      level: 1,
      steps: [],
      state: "kept",
      decision: "auto"
    })

    Retention.prune()
    assert sources(p) == ~w(a c d open)
    assert sources(p <> "-other") == ~w(x y)
  end

  test "all patients together keep at most max_closed_incidents, the oldest go first",
       %{patient: p, cfg: cfg} do
    Repo.delete_all(from(i in Healer.Incidents.Incident, where: i.status == "closed"))
    Application.put_env(:healer, :retention, Keyword.merge(cfg, max_closed_incidents: 3))
    # One sender: levelled between its patients, the oldest of each first.
    closed_incidents(p <> "-1", ~w(a b c), "ingest:one")
    closed_incidents(p <> "-2", ~w(d), "ingest:one", 98)

    Retention.prune()
    assert sources(p <> "-1") == ~w(b c)
    assert sources(p <> "-2") == ~w(d)

    Application.put_env(:healer, :retention, Keyword.merge(cfg, max_closed_incidents: 0))
    Retention.prune()
    assert sources(p <> "-2") == []
  end

  test "a sender that floods a patient's closed incidents evicts its own, not another sender's",
       %{patient: p, cfg: cfg} do
    Application.put_env(
      :healer,
      :retention,
      Keyword.merge(cfg, max_closed_incidents_per_patient: 4, batch: 1)
    )

    # The operator probe's evidence is older than the flood.
    closed_incidents(p, ~w(op1 op2), "probe:operator", 200)
    closed_incidents(p, ~w(f1 f2 f3 f4 f5 f6), "ingest:flood")

    Retention.prune()
    assert sources(p) == ~w(f5 f6 op1 op2)

    signals =
      Repo.all(from e in SignalEvent, where: e.patient == ^p, select: e.source) |> Enum.sort()

    assert signals == ~w(f5 f6 op1 op2)
  end

  test "the bound on all patients evicts the flooding sender's incidents first",
       %{patient: p, cfg: cfg} do
    Repo.delete_all(from(i in Healer.Incidents.Incident, where: i.status == "closed"))
    Application.put_env(:healer, :retention, Keyword.merge(cfg, max_closed_incidents: 4))

    closed_incidents(p, ~w(op1 op2), "probe:operator", 200)
    for n <- 1..3, do: closed_incidents("#{p}-made-up-#{n}", ["f#{n}a", "f#{n}b"], "ingest:flood")

    Retention.prune()
    assert sources(p) == ~w(op1 op2)

    left =
      Repo.aggregate(
        from(i in Healer.Incidents.Incident, where: like(i.patient, ^"#{p}-made-up-%")),
        :count
      )

    # The flood's level (2) is levelled again between its three made-up
    # patients: less than one each.
    assert left == 0
  end

  test "the bound on all patients levels a shared sender's incidents between its patients",
       %{patient: p, cfg: cfg} do
    Repo.delete_all(from(i in Healer.Incidents.Incident, where: i.status == "closed"))
    Application.put_env(:healer, :retention, Keyword.merge(cfg, max_closed_incidents: 4))

    # One collector's token opens both; the other patient's are older.
    closed_incidents(p <> "-other", ~w(o1 o2), "ingest:shared", 200)
    closed_incidents(p, ~w(f1 f2 f3 f4 f5 f6), "ingest:shared")

    Retention.prune()
    assert sources(p <> "-other") == ~w(o1 o2)
    assert sources(p) == ~w(f5 f6)
  end

  test "an incident that holds another sender's signals isn't evicted on its opener's account",
       %{patient: p, cfg: cfg} do
    Application.put_env(
      :healer,
      :retention,
      Keyword.merge(cfg, max_closed_incidents_per_patient: 1)
    )

    # The flood opens an incident the operator probe then reports to.
    {:ok, shared} = Triage.ingest(signal(p, %{source: "shared"}), "ingest:flood")
    {:ok, ^shared} = Triage.ingest(signal(p, %{source: "shared"}), "probe:operator")
    at = DateTime.add(DateTime.utc_now(), -300, :second)

    Repo.update_all(from(i in Healer.Incidents.Incident, where: i.id == ^shared),
      set: [status: "closed", closed_at: at, first_seen_at: at]
    )

    closed_incidents(p, ~w(f1 f2), "ingest:flood")

    Retention.prune()
    assert sources(p) == ~w(f2 shared)
  end

  test "the closed-incident bounds read indexes by opener" do
    for cols <- ["(patient, opener, first_seen_at)", "(opener, first_seen_at)"] do
      assert %{num_rows: 1} =
               Repo.query!(
                 "SELECT 1 FROM pg_indexes WHERE tablename = 'incidents' AND indexdef LIKE '%#{cols}%'"
               )
    end
  end

  test "the per-patient incident bound reads an index" do
    assert %{num_rows: 1} =
             Repo.query!(
               "SELECT 1 FROM pg_indexes WHERE tablename = 'incidents' AND indexdef LIKE '%(patient, first_seen_at)%'"
             )
  end

  test "the pruner runs on its own every interval_ms", %{patient: p, cfg: cfg} do
    Application.put_env(:healer, :retention, Keyword.merge(cfg, max_age_days: 0))
    {:ok, _} = Triage.ingest(signal(p))
    send(Retention, :prune)
    eventually(fn -> count(p) == 0 end)
    # A round that fails is logged; the pruner carries on.
    Application.put_env(:healer, :retention, Keyword.merge(cfg, max_age_days: :bad))
    send(Retention, :prune)
    :sys.get_state(Retention)
    assert Process.alive?(Process.whereis(Retention))
  end
end
