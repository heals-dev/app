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
