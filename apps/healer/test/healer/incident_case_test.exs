defmodule Healer.Incident.CaseTest do
  use Healer.DataCase, async: false

  alias Healer.Incident.Case
  alias Healer.Incidents
  alias Healer.Incidents.Incident
  alias Healer.Triage

  @moduletag :capture_log

  setup do
    triage = Application.fetch_env!(:healer, :triage)
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)
    %{triage: triage}
  end

  defp quiet(triage, ms),
    do: Application.put_env(:healer, :triage, Keyword.put(triage, :quiet_after_ms, ms))

  defp key(p), do: {p, HealCore.Signal.fingerprint(signal(p))}

  test "a process that never stored a signal opens nothing, and ends when it goes quiet", %{
    patient: p,
    triage: triage
  } do
    quiet(triage, 50)

    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:healer, :incident, :opened],
        [:healer, :incident, :closed]
      ])

    # Started (as when a first store failed) with no signal recorded through it.
    {:ok, pid} =
      DynamicSupervisor.start_child(Healer.IncidentSupervisor, {Case, {key(p), signal(p), "x"}})

    mon = Process.monitor(pid)
    assert_receive {:DOWN, ^mon, _, _, :normal}, 5_000
    refute_received {[:healer, :incident, _], ^ref, _, _}
    assert Incidents.for_patient(p) == []
  end

  test "a resumed incident that gets no signal still closes when it goes quiet", %{
    patient: p,
    triage: triage
  } do
    {:ok, id} = Triage.ingest(signal(p))
    [{pid, _}] = Registry.lookup(Healer.IncidentRegistry, key(p))
    mon = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^mon, _, _, :killed}

    quiet(triage, 50)
    ref = :telemetry_test.attach_event_handlers(self(), [[:healer, :incident, :closed]])
    assert Triage.resume_open() >= 1
    assert_receive {[:healer, :incident, :closed], ^ref, _, %{incident: %{id: ^id}}}, 5_000
    assert Incidents.list_open() |> Enum.filter(&(&1.patient == p)) == []
  end

  test "a duplicate of a signal whose incident closed opens no incident", %{
    patient: p,
    triage: triage
  } do
    quiet(triage, 50)
    s = signal(p)
    {:ok, id} = Triage.ingest(s, "ingest:am")
    [{pid, _}] = Registry.lookup(Healer.IncidentRegistry, key(p))
    mon = Process.monitor(pid)
    assert_receive {:DOWN, ^mon, _, _, :normal}, 5_000
    assert %{status: "closed", signal_count: 1} = Incidents.get(id)

    ref = :telemetry_test.attach_event_handlers(self(), [[:healer, :incident, :opened]])

    # The same alert sent again: its answer is the incident that holds it.
    assert {:ok, ^id} = Triage.ingest(s, "ingest:am")
    refute_received {[:healer, :incident, :opened], ^ref, _, _}
    assert [%{id: ^id}] = Incidents.for_patient(p)
    eventually(fn -> Registry.lookup(Healer.IncidentRegistry, key(p)) == [] end)

    # A new signal of the same problem opens a new incident, with that signal.
    assert {:ok, new} = Triage.ingest(signal(p), "ingest:am")
    assert new != id
    assert_received {[:healer, :incident, :opened], ^ref, %{signal_count: 1}, _}
    assert %{status: "open", signal_count: 1} = Incidents.get(new)
  end

  test "a close the database refuses is retried, then the process ends without a crash", %{
    patient: p,
    triage: triage
  } do
    quiet(triage, 50)
    {:ok, id} = Triage.ingest(signal(p))
    [{pid, _}] = Registry.lookup(Healer.IncidentRegistry, key(p))
    sup = Process.whereis(Healer.IncidentSupervisor)
    mon = Process.monitor(pid)

    # The row goes away under the process: every close of it fails.
    Repo.delete!(%Incident{id: id})

    assert_receive {:DOWN, ^mon, _, _, {:shutdown, :close_failed}}, 5_000
    # Nothing restarted it (no new incident opened by a restart, nothing
    # left holding a slot in the caps), and the supervisor is the same one.
    assert Registry.lookup(Healer.IncidentRegistry, key(p)) == []
    assert Incidents.list_open() |> Enum.filter(&(&1.patient == p)) == []
    assert Process.whereis(Healer.IncidentSupervisor) == sup
  end

  test "incident processes that crash one after another can't end the shared supervisor", %{
    patient: p
  } do
    sup = Process.whereis(Healer.IncidentSupervisor)
    sup_mon = Process.monitor(sup)

    for i <- 1..8 do
      {:ok, _} = Triage.ingest(signal("#{p}-#{i}"))
      [{pid, _}] = Registry.lookup(Healer.IncidentRegistry, key("#{p}-#{i}"))
      mon = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^mon, _, _, :killed}
    end

    refute_receive {:DOWN, ^sup_mon, _, _, _}, 200
    assert Process.whereis(Healer.IncidentSupervisor) == sup

    # A crashed incident stays open in the database and its next signal
    # resumes it.
    {:ok, id} = Triage.ingest(signal("#{p}-1"))
    assert Incidents.get(id).signal_count == 2
  end
end
