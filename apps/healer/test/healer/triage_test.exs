defmodule Healer.TriageTest do
  use Healer.DataCase, async: false

  alias Healer.{Incidents, Triage}
  alias Healer.Incidents.Incident

  @moduletag :capture_log

  test "the first signal opens an incident; the same fingerprint joins it", %{patient: p} do
    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:healer, :incident, :opened],
        [:healer, :incident, :updated]
      ])

    assert {:ok, id} = Triage.ingest(signal(p, %{severity: :warning}))
    assert {:ok, ^id} = Triage.ingest(signal(p, %{severity: :error}))

    assert_receive {[:healer, :incident, :opened], ^ref, _, %{incident: %Incident{id: ^id}}}
    assert_receive {[:healer, :incident, :updated], ^ref, %{signal_count: 2}, _}

    incident = Incidents.get(id)

    assert %{status: "open", signal_count: 2, severity: "error", kind: "crash", patient: ^p} =
             incident

    assert length(Incidents.signals(id)) == 2
    assert [%{id: ^id}] = Incidents.for_patient(p)
  end

  test "a different subject, source, kind or patient is a different incident", %{patient: p} do
    {:ok, base} = Triage.ingest(signal(p))
    {:ok, subject} = Triage.ingest(signal(p, %{subject: "order-7"}))
    {:ok, source} = Triage.ingest(signal(p, %{source: "Elixir.Payments.Worker"}))
    {:ok, kind} = Triage.ingest(signal(p, %{kind: :supervisor_gave_up}))
    {:ok, other} = Triage.ingest(signal(p <> "-b"))

    assert length(Enum.uniq([base, subject, source, kind, other])) == 5
  end

  test "a redelivered signal is stored once", %{patient: p} do
    s = signal(p)
    {:ok, id} = Triage.ingest(s)
    {:ok, ^id} = Triage.ingest(s)

    assert Incidents.get(id).signal_count == 1
    assert length(Incidents.signals(id)) == 1
  end

  test "severity only goes up, and last_seen only goes forward", %{patient: p} do
    later = ~U[2026-12-10 12:00:10.000000Z]
    {:ok, id} = Triage.ingest(signal(p, %{severity: :critical, at: later}))
    {:ok, ^id} = Triage.ingest(signal(p, %{severity: :info, at: ~U[2026-12-10 12:00:00.000000Z]}))

    incident = Incidents.get(id)
    assert incident.severity == "critical"
    assert incident.last_seen_at == later
  end

  test "an incident resumes from the database after its process dies", %{patient: p} do
    {:ok, id} = Triage.ingest(signal(p))

    [{pid, _}] =
      Registry.lookup(Healer.IncidentRegistry, {p, HealCore.Signal.fingerprint(signal(p))})

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}

    assert {:ok, ^id} = Triage.ingest(signal(p))
    assert Incidents.get(id).signal_count == 2
  end

  test "an incident closes after the quiet period, and the next signal opens a new one", %{
    patient: p
  } do
    triage = Application.fetch_env!(:healer, :triage)
    Application.put_env(:healer, :triage, Keyword.put(triage, :quiet_after_ms, 50))
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    ref = :telemetry_test.attach_event_handlers(self(), [[:healer, :incident, :closed]])
    {:ok, first} = Triage.ingest(signal(p))

    assert_receive {[:healer, :incident, :closed], ^ref, _, %{incident: %{id: ^first}}}, 1_000
    assert %{status: "closed", closed_at: %DateTime{}} = Incidents.get(first)
    assert Incidents.list_open() |> Enum.filter(&(&1.patient == p)) == []

    eventually(fn ->
      Registry.lookup(Healer.IncidentRegistry, {p, HealCore.Signal.fingerprint(signal(p))}) == []
    end)

    {:ok, second} = Triage.ingest(signal(p))
    assert second != first
  end

  test "open incidents are listed, most recent first", %{patient: p} do
    {:ok, older} = Triage.ingest(signal(p, %{at: ~U[2026-12-10 12:00:00.000000Z]}))
    {:ok, newer} = Triage.ingest(signal(p, %{subject: "x", at: ~U[2026-12-10 12:05:00.000000Z]}))

    ids = Incidents.list_open() |> Enum.filter(&(&1.patient == p)) |> Enum.map(& &1.id)
    assert ids == [newer, older]
  end

  # The registry removes a dead process's entry from a partition process.
  # Suspending that partition holds the registry in the stale state a real
  # race leaves for a moment: the key still points at a dead process.
  defp hold_registry_cleanup do
    partition = Module.concat(Healer.IncidentRegistry, "PIDPartition0")
    :sys.suspend(partition)
    on_exit(fn -> :sys.resume(partition) end)
    partition
  end

  defp case_pid(p),
    do:
      hd(Registry.lookup(Healer.IncidentRegistry, {p, HealCore.Signal.fingerprint(signal(p))}))
      |> elem(0)

  test "a signal arriving right after its incident process crashed is retried and kept", %{
    patient: p
  } do
    {:ok, id} = Triage.ingest(signal(p))
    partition = hold_registry_cleanup()

    old = case_pid(p)
    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}

    :sys.resume(partition)
    assert {:ok, ^id} = Triage.ingest(signal(p))
    assert Incidents.get(id).signal_count == 2
  end

  test "if the incident process stays unreachable, triage gives up with an error", %{patient: p} do
    {:ok, _} = Triage.ingest(signal(p))
    partition = hold_registry_cleanup()

    pid = case_pid(p)
    :ok = DynamicSupervisor.terminate_child(Healer.IncidentSupervisor, pid)

    assert {:error, :incident_unavailable} = Triage.ingest(signal(p))

    :sys.resume(partition)

    eventually(fn ->
      Registry.lookup(Healer.IncidentRegistry, {p, HealCore.Signal.fingerprint(signal(p))}) == []
    end)

    assert {:ok, _} = Triage.ingest(signal(p))
  end

  test "a stale quiet timer is ignored", %{patient: p} do
    {:ok, id} = Triage.ingest(signal(p))
    pid = case_pid(p)
    send(pid, {:quiet, make_ref()})

    assert {:ok, ^id} = Triage.ingest(signal(p))
    assert Process.alive?(pid)
    assert Incidents.get(id).status == "open"
  end

  test "many first signals at once still make exactly one incident", %{patient: p} do
    ids =
      1..20
      |> Enum.map(fn _ -> Task.async(fn -> Triage.ingest(signal(p)) end) end)
      |> Enum.map(&Task.await/1)
      |> Enum.map(fn {:ok, id} -> id end)
      |> Enum.uniq()

    assert [id] = ids
    assert Incidents.get(id).signal_count == 20
  end

  test "a stuck incident process times out instead of being retried", %{patient: p} do
    triage = Application.fetch_env!(:healer, :triage)
    Application.put_env(:healer, :triage, Keyword.put(triage, :record_timeout_ms, 50))
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    {:ok, _} = Triage.ingest(signal(p))
    pid = case_pid(p)
    :sys.suspend(pid)

    assert {:timeout, _} = catch_exit(Triage.ingest(signal(p)))
    :sys.resume(pid)
  end

  test "on startup, incidents that went quiet while the healer was down are closed", %{patient: p} do
    {:ok, stale} = Triage.ingest(signal(p, %{at: ~U[2026-12-10 10:00:00.000000Z]}))
    {:ok, fresh} = Triage.ingest(signal(p, %{subject: "recent", at: DateTime.utc_now()}))

    assert Incidents.close_stale(~U[2026-12-10 12:00:00.000000Z]) >= 1
    assert %{status: "closed", closed_at: ~U[2026-12-10 12:00:00.000000Z]} = Incidents.get(stale)
    assert %{status: "open"} = Incidents.get(fresh)
  end

  test "the startup sweep runs only when enabled", %{patient: p} do
    {:ok, stale} = Triage.ingest(signal(p, %{at: ~U[2020-01-01 00:00:00.000000Z]}))
    assert Healer.Application.close_stale_on_start() == 0
    assert Incidents.get(stale).status == "open"

    triage = Application.fetch_env!(:healer, :triage)
    Application.put_env(:healer, :triage, Keyword.put(triage, :close_stale_on_start, true))
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    assert Healer.Application.close_stale_on_start() >= 1
    assert Incidents.get(stale).status == "closed"
  end

  test "whole-second timestamps are stored (sources don't all send microseconds)", %{patient: p} do
    {:ok, id} = Triage.ingest(signal(p, %{at: ~U[2026-12-10 12:00:00Z]}))
    assert Incidents.get(id).first_seen_at == ~U[2026-12-10 12:00:00.000000Z]
    {:ok, ^id} = Triage.ingest(signal(p, %{at: ~U[2026-12-10 12:00:05Z]}))
    assert Incidents.get(id).last_seen_at == ~U[2026-12-10 12:00:05.000000Z]
  end
end
