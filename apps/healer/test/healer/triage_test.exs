defmodule Healer.TriageTest do
  use Healer.DataCase, async: false

  alias Healer.Healing.Health
  alias Healer.{Incidents, Triage}
  alias Healer.Incidents.Incident
  alias Healer.Ingest.{Router, Throttle}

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

  test "a signal of another problem with the same fingerprint never joins its incident", %{
    patient: p
  } do
    # The 64-bit fingerprint of `victim`, held by an incident of another
    # problem (a precomputed collision).
    victim = signal(p, %{source: "Elixir.Payments.Worker"})
    {:ok, victim} = Triage.normalize(victim)
    collider = signal(p, %{source: "attacker-chosen", subject: "x"})
    key = {p, HealCore.Signal.fingerprint(victim)}

    {:ok, _} =
      DynamicSupervisor.start_child(
        Healer.IncidentSupervisor,
        {Healer.Incident.Case, {key, collider, "ingest:token-9"}}
      )

    {:ok, taken} = Triage.ingest(collider, "ingest:token-9")
    {:ok, id} = Triage.ingest(victim)
    assert id != taken

    assert %{source: "Elixir.Payments.Worker", subject: nil, fingerprint: wide} =
             Incidents.get(id)

    assert wide == binary_part(HealCore.Signal.digest(victim), 0, 32)
    assert Incidents.get(taken).signal_count == 1
    # Its next signals join it there.
    assert {:ok, ^id} = Triage.ingest(signal(p, %{source: "Elixir.Payments.Worker"}))
  end

  test "what triage keeps is copied out of the body it was decoded from", %{patient: p} do
    body = String.duplicate("b", 100_000) <> p <> String.duplicate("q", 100)
    patient = binary_part(body, 100_000, byte_size(p) + 100)
    source = binary_part(body, 0, 200)
    assert :binary.referenced_byte_size(patient) > 100_000

    {:ok, s} = Triage.normalize(signal(patient, %{source: source, data: %{"k" => source}}))

    for b <- [s.patient, s.source, s.data["k"]] do
      assert :binary.referenced_byte_size(b) < 1_000
    end

    {:ok, _} = Triage.ingest(signal(patient, %{source: source}))

    [{{key, _fp}, _pid}] =
      Registry.select(Healer.IncidentRegistry, [
        {{:"$1", :"$2", :_}, [{:==, {:element, 1, :"$1"}, patient}], [{{:"$1", :"$2"}}]}
      ])

    assert :binary.referenced_byte_size(key) < 1_000
  end

  test "a different subject, source, kind or patient is a different incident", %{patient: p} do
    {:ok, base} = Triage.ingest(signal(p))
    {:ok, subject} = Triage.ingest(signal(p, %{subject: "order-7"}))
    {:ok, source} = Triage.ingest(signal(p, %{source: "Elixir.Payments.Worker"}))
    {:ok, kind} = Triage.ingest(signal(p, %{kind: :supervisor_gave_up}))
    {:ok, other} = Triage.ingest(signal(p <> "-b"))

    assert length(Enum.uniq([base, subject, source, kind, other])) == 5
  end

  test "one sender can't claim another sender's signal id", %{patient: p} do
    s = %{signal(p) | id: "am-fingerprint-startsAt"}
    {:ok, id} = Triage.ingest(%{s | severity: :info}, "ingest:token-1")
    {:ok, ^id} = Triage.ingest(s, "ingest:token-2")
    # Each sender's own redelivery is still ignored.
    {:ok, ^id} = Triage.ingest(s, "ingest:token-2")

    assert Incidents.get(id).signal_count == 2
    assert Incidents.get(id).severity == "error"
    assert length(Incidents.signals(id)) == 2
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

  test "a future-dated signal can't keep its incident from going stale", %{patient: p} do
    future = DateTime.add(DateTime.utc_now(), 365, :day)
    {:ok, opened} = Triage.ingest(signal(p, %{at: future}))
    {:ok, joined} = Triage.ingest(signal(p, %{subject: "later", at: DateTime.utc_now()}))
    {:ok, ^joined} = Triage.ingest(signal(p, %{subject: "later", at: future}))

    for id <- [opened, joined] do
      incident = Incidents.get(id)
      cap = DateTime.add(DateTime.utc_now(), 31, :second)
      assert DateTime.compare(incident.first_seen_at, cap) == :lt
      assert DateTime.compare(incident.last_seen_at, cap) == :lt
    end

    assert Incidents.close_stale(DateTime.add(DateTime.utc_now(), 1, :hour)) >= 2
    assert Incidents.get(opened).status == "closed"
    assert Incidents.get(joined).status == "closed"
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

  # An incident still inside its quiet period when the healer stopped has no
  # process (and no quiet timer) after the restart: the startup sweep leaves
  # it open, so it resumes it, and it closes after a quiet period with no
  # signal at all.
  test "on startup, open incidents not yet quiet are resumed and close when quiet", %{patient: p} do
    triage = Application.fetch_env!(:healer, :triage)

    Application.put_env(
      :healer,
      :triage,
      triage |> Keyword.put(:quiet_after_ms, 1_000) |> Keyword.put(:close_stale_on_start, true)
    )

    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    {:ok, id} = Triage.ingest(signal(p, %{at: DateTime.utc_now()}))
    key = {p, HealCore.Signal.fingerprint(signal(p))}
    [{pid, opener}] = Registry.lookup(Healer.IncidentRegistry, key)
    # The healer stops: the process and its timer are gone, the row stays open.
    :ok = DynamicSupervisor.terminate_child(Healer.IncidentSupervisor, pid)
    eventually(fn -> Registry.lookup(Healer.IncidentRegistry, key) == [] end)

    ref = :telemetry_test.attach_event_handlers(self(), [[:healer, :incident, :closed]])
    Healer.Application.close_stale_on_start()
    assert Incidents.get(id).status == "open"
    # Resumed under its opener, so it counts under the opener's caps again.
    assert [{_resumed, ^opener}] = Registry.lookup(Healer.IncidentRegistry, key)

    assert_receive {[:healer, :incident, :closed], ^ref, _, %{incident: %{id: ^id}}}, 3_000
    assert %{status: "closed"} = Incidents.get(id)
  end

  test "whole-second timestamps are stored (sources don't all send microseconds)", %{patient: p} do
    {:ok, id} = Triage.ingest(signal(p, %{at: ~U[2026-12-10 12:00:00Z]}))
    assert Incidents.get(id).first_seen_at == ~U[2026-12-10 12:00:00.000000Z]
    {:ok, ^id} = Triage.ingest(signal(p, %{at: ~U[2026-12-10 12:00:05Z]}))
    assert Incidents.get(id).last_seen_at == ~U[2026-12-10 12:00:05.000000Z]
  end

  describe "signals the database can't store" do
    alias Healer.Incident.Case
    alias Healer.Incidents.SignalEvent
    import Ecto.Query

    test "an overlong or NUL id, or a bad patient, is rejected without a crash", %{patient: p} do
      assert {:error, {:invalid_signal, :id}} =
               Triage.ingest(%{signal(p) | id: String.duplicate("x", 256)})

      assert {:error, {:invalid_signal, :id}} = Triage.ingest(%{signal(p) | id: "a\0b"})

      assert {:error, {:invalid_signal, :patient}} =
               Triage.ingest(%{signal(p) | patient: String.duplicate("p", 300)})

      assert {:ok, _} = Triage.ingest(signal(p))
    end

    test "a time, kind or severity the database can't store is rejected before the open lock",
         %{patient: p} do
      # Another sender holds the open lock: a rejected signal never waits on it.
      test = self()

      holder =
        spawn(fn ->
          :global.set_lock({{Triage, :open}, self()}, [node()])
          send(test, :locked)
          Process.sleep(:infinity)
        end)

      assert_receive :locked
      on_exit(fn -> Process.exit(holder, :kill) end)

      ancient = DateTime.new!(Date.new!(-9999, 1, 1), ~T[00:00:00], "Etc/UTC")

      for {bad, field} <- [
            {%{signal(p) | at: ancient}, :at},
            {%{signal(p) | at: ~U[1969-12-31 23:59:59Z]}, :at},
            {%{signal(p) | at: ~N[2026-12-10 12:00:00]}, :at},
            {%{signal(p) | at: nil}, :at},
            {%{signal(p) | kind: :made_up}, :kind},
            {%{signal(p) | severity: "error"}, :severity}
          ] do
        task = Task.async(fn -> Triage.ingest(bad, "ingest:old-clock") end)
        assert {:error, {:invalid_signal, ^field}} = Task.await(task, 2_000)
      end

      Process.exit(holder, :kill)
      assert {:ok, _} = Triage.ingest(signal(p, %{at: ~U[1970-01-01 00:00:00Z]}))
    end

    test "a time in another zone is stored as the same instant in UTC", %{patient: p} do
      berlin = %DateTime{
        year: 2026,
        month: 12,
        day: 10,
        hour: 13,
        minute: 0,
        second: 0,
        microsecond: {0, 0},
        time_zone: "Europe/Berlin",
        zone_abbr: "CET",
        utc_offset: 3600,
        std_offset: 0
      }

      assert {:ok, id} = Triage.ingest(signal(p, %{at: berlin}))
      assert Incidents.get(id).first_seen_at == ~U[2026-12-10 12:00:00.000000Z]
    end

    test "NUL bytes, invalid UTF-8 and overlong strings are made storable", %{patient: p} do
      bad = %{
        signal(p)
        | source: "src\0" <> String.duplicate("é", 200),
          subject: <<"sub", 0xFF, 0>>,
          data: %{"msg" => "a\0b", <<"k", 0>> => [String.duplicate("z", 10_000)]}
      }

      assert {:ok, _} = Triage.ingest(bad)
      [e] = Repo.all(from e in SignalEvent, where: e.patient == ^p)
      assert byte_size(e.source) <= 255 and String.valid?(e.source)
      refute String.contains?(e.source <> e.subject, <<0>>)
      assert e.data["msg"] == "a\uFFFDb"
      assert [long] = e.data["k\uFFFD"]
      assert byte_size(long) == 4_096
    end

    test "a store the database refuses is that signal's error; the incident lives", %{patient: p} do
      {:ok, _} = Triage.ingest(signal(p))

      [{pid, _}] =
        Registry.lookup(Healer.IncidentRegistry, {p, HealCore.Signal.fingerprint(signal(p))})

      assert {:error, {:store_failed, _}} =
               Case.record(pid, %{signal(p) | id: String.duplicate("x", 300)})

      assert Process.alive?(pid)
      assert {:ok, _} = Case.record(pid, signal(p))
    end

    test "both entry paths: a probe session and HTTP ingest", %{patient: p} do
      alias Healer.ProbeLink.Session
      alias Heals.V1

      {:cont, _, s} =
        Session.handle(
          %V1.ProbeMessage{
            body:
              {:hello,
               %V1.Hello{
                 probe_nonce: :crypto.strong_rand_bytes(16),
                 patient: p,
                 protocol_version: HealProtocol.version()
               }}
          },
          Session.new()
        )

      wire = HealProtocol.Convert.signal_to_wire(%{signal(p) | id: String.duplicate("i", 400)})
      nul = HealProtocol.Convert.signal_to_wire(%{signal(p) | data: %{"m" => "x\0y"}})

      {:cont, [], s} =
        Session.handle(
          %V1.ProbeMessage{body: {:signals, %V1.SignalBatch{signals: [wire, nul]}}},
          s
        )

      assert s.rejected == 1 and s.accepted == 1
      Session.close(s)

      alert = %{
        "status" => "firing",
        "labels" => %{"alertname" => "A\0B", "heals_patient" => p},
        "startsAt" => "2026-12-10T12:00:00Z",
        "fingerprint" => String.duplicate("f", 400)
      }

      conn =
        Plug.Test.conn(
          :post,
          "/ingest/alertmanager",
          Jason.encode!(%{"alerts" => [alert, %{alert | "fingerprint" => "ok"}]})
        )
        |> Map.put(:host, "localhost")
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Router.call([])

      assert %{"accepted" => 1, "rejected" => 1} = Jason.decode!(conn.resp_body)
    end
  end

  test "past the per-patient cap, new fingerprints share one overflow incident", %{patient: p} do
    triage = Application.fetch_env!(:healer, :triage)
    Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_per_patient, 2))
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    ids = for i <- 1..5, do: elem(Triage.ingest(signal(p, %{source: "src-#{i}"})), 1)
    assert length(Enum.uniq(ids)) == 3

    incidents = Incidents.for_patient(p)

    assert [%{source: "heals.overflow", signal_count: 3, kind: "crash"}] =
             Enum.filter(incidents, &(&1.source == "heals.overflow"))

    # An existing incident still takes its own signals.
    assert {:ok, hd(ids)} == Triage.ingest(signal(p, %{source: "src-1"}))
  end

  test "a patient name with control characters is logged escaped, not as a new line", %{
    patient: p
  } do
    triage = Application.fetch_env!(:healer, :triage)
    Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_per_patient, 1))
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    forged = p <> "\n[error] healer: forged line"

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        for i <- 1..2, do: {:ok, _} = Triage.ingest(signal(forged, %{source: "src-#{i}"}))
      end)

    assert log =~ "open incidents from"
    assert log =~ ~S(\n[error] healer: forged line)
    refute log =~ "\n[error] healer: forged line"
  end

  test "one sender at a patient's cap doesn't push the patient's probe into overflow", %{
    patient: p
  } do
    triage = Application.fetch_env!(:healer, :triage)
    Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_per_patient, 2))
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    # An ingest token allowed to report for p fills its share of p's room.
    for i <- 1..5,
        do: {:ok, _} = Triage.ingest(signal(p, %{source: "flood-#{i}"}), "ingest:token-1")

    # The probe's own signals still open their own incidents, with their own
    # source, so a runbook can match them.
    {:ok, id} = Triage.ingest(signal(p, %{source: "probe-src"}))
    assert Incidents.get(id).source == "probe-src"

    # The flood went to an overflow of its own, not one shared with the probe.
    [flood_overflow] =
      Enum.filter(Incidents.for_patient(p), &(&1.source == "heals.overflow"))

    assert flood_overflow.signal_count == 3

    # The probe has its own cap, and its own overflow past it.
    {:ok, _} = Triage.ingest(signal(p, %{source: "probe-src-2"}))
    {:ok, probe_overflow} = Triage.ingest(signal(p, %{source: "probe-src-3"}))
    assert probe_overflow != flood_overflow.id
    assert Incidents.get(probe_overflow).source == "heals.overflow"
  end

  describe "caps under load" do
    import Ecto.Query

    setup do
      triage = Application.fetch_env!(:healer, :triage)
      on_exit(fn -> Application.put_env(:healer, :triage, triage) end)
      %{triage: triage}
    end

    test "concurrent senders can't overrun the per-patient cap", %{patient: p, triage: triage} do
      Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_per_patient, 3))

      1..40
      |> Task.async_stream(fn i -> Triage.ingest(signal(p, %{source: "race-#{i}"})) end,
        max_concurrency: 40
      )
      |> Enum.each(fn {:ok, {:ok, _}} -> :ok end)

      open =
        Registry.count_select(Healer.IncidentRegistry, [
          {{{:"$1", :_}, :_, :_}, [{:==, :"$1", p}], [true]}
        ])

      # Three of its own plus the one overflow incident.
      assert open == 4
    end

    test "the healer's contract breaches count per patient, not as one principal", %{
      patient: p,
      triage: triage
    } do
      Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_per_principal, 2))
      sender = Health.contract_sender()

      ids =
        for i <- 1..4 do
          {:ok, id} =
            Triage.ingest(signal("#{p}-c#{i}", %{kind: :vital, source: "contract/r"}), sender)

          id
        end

      for {id, i} <- Enum.with_index(ids, 1) do
        assert %{patient: patient, source: "contract/r"} = Incidents.get(id)
        assert patient == "#{p}-c#{i}"
      end
    end

    test "overflow warnings are rate limited per principal and count what was dropped", %{
      patient: p,
      triage: triage
    } do
      Application.put_env(
        :healer,
        :triage,
        triage
        |> Keyword.put(:max_open_per_patient, 1)
        |> Keyword.put(:log_lines_per_second, 0.001)
        |> Keyword.put(:log_lines_burst, 1)
      )

      on_exit(&Throttle.reset/0)

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          for i <- 1..6,
              do: {:ok, _} = Triage.ingest(signal(p, %{source: "src-#{i}"}), "ingest:w")

          {0, 3} =
            Healer.Ingest.record(
              [signal(p, %{id: String.duplicate("x", 300)})]
              |> List.duplicate(3)
              |> List.flatten(),
              "ingest:w2"
            )
        end)

      assert length(Regex.scan(~r/open incidents from/, log)) == 1
      assert length(Regex.scan(~r/signal rejected/, log)) == 1
    end

    test "one principal reporting for many patients can't fill the global cap for others", %{
      patient: p,
      triage: triage
    } do
      open_now = Registry.count(Healer.IncidentRegistry)

      Application.put_env(
        :healer,
        :triage,
        triage
        |> Keyword.put(:max_open_per_principal, 3)
        |> Keyword.put(:max_open_total, open_now + 9)
      )

      # The flooding sender names 20 patients; it opens 3, then one more for
      # each patient holding none (below its fair share) until twice the cap
      # (6), then its own overflow.
      for i <- 1..20,
          do: {:ok, _} = Triage.ingest(signal("#{p}-flood-#{i}", %{}), "ingest:token-1")

      flood =
        Registry.count_select(Healer.IncidentRegistry, [
          {{:_, :_, :"$1"}, [{:==, :"$1", "ingest:token-1"}], [true]}
        ])

      assert flood == 7
      assert Registry.count(Healer.IncidentRegistry) == open_now + 7

      # Another sender still opens its own incident, below the global cap.
      {:ok, id} = Triage.ingest(signal("#{p}-other", %{}), "ingest:token-2")
      assert Incidents.get(id).patient == "#{p}-other"

      # A probe's signals count per patient, without naming a principal.
      {:ok, probe_id} = Triage.ingest(signal(p, %{source: "probe-src"}))
      assert Incidents.get(probe_id).source == "probe-src"
    end

    test "a sender's cap is shared between its patients: the largest holder overflows first", %{
      patient: p,
      triage: triage
    } do
      Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_per_principal, 4))
      sender = "ingest:shared-collector"

      # One patient behind the sender fills the sender's cap, then overflows.
      for i <- 1..6, do: {:ok, _} = Triage.ingest(signal("#{p}-a", %{source: "a-#{i}"}), sender)

      # Another patient behind the same sender still opens incidents of its
      # own, up to its fair share (4 / 2 holders = 2).
      for i <- 1..2 do
        {:ok, id} = Triage.ingest(signal("#{p}-b", %{source: "b-#{i}"}), sender)
        assert %{patient: patient, source: source} = Incidents.get(id)
        assert {patient, source} == {"#{p}-b", "b-#{i}"}
      end

      {:ok, id} = Triage.ingest(signal("#{p}-b", %{source: "b-3"}), sender)
      assert %{patient: "heals.overflow", source: "heals.overflow"} = Incidents.get(id)

      # The largest holder stays in its overflow.
      {:ok, id} = Triage.ingest(signal("#{p}-a", %{source: "a-7"}), sender)
      assert Incidents.get(id).source == "heals.overflow"
    end

    test "a capped sender reaches its open overflow without the open lock", %{
      patient: p,
      triage: triage
    } do
      Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_per_principal, 1))
      {:ok, _} = Triage.ingest(signal("#{p}-a", %{}), "ingest:capped")
      # b's fair share; then the principal is at twice its cap.
      {:ok, _} = Triage.ingest(signal("#{p}-b", %{}), "ingest:capped")
      {:ok, overflow} = Triage.ingest(signal("#{p}-c", %{}), "ingest:capped")

      # Another sender holds the lock (opening an incident, say).
      test = self()

      holder =
        spawn(fn ->
          :global.set_lock({{Triage, :open}, self()}, [node()])
          send(test, :locked)
          Process.sleep(:infinity)
        end)

      assert_receive :locked
      on_exit(fn -> Process.exit(holder, :kill) end)

      task = Task.async(fn -> Triage.ingest(signal("#{p}-d", %{}), "ingest:capped") end)
      assert {:ok, ^overflow} = Task.await(task, 2_000)
    end

    test "an ingest token is its own principal, through the router", %{patient: p, triage: triage} do
      Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_per_principal, 1))
      ingest = Application.fetch_env!(:healer, :http_ingest)
      tok = String.duplicate("t", 40)

      Application.put_env(
        :healer,
        :http_ingest,
        Keyword.put(ingest, :tokens, [%{token: tok, patients: :any, id: "token-1"}])
      )

      on_exit(fn -> Application.put_env(:healer, :http_ingest, ingest) end)
      Throttle.reset()

      alerts =
        for i <- 1..3,
            do: %{
              "status" => "firing",
              "labels" => %{"alertname" => "A#{i}", "heals_patient" => "#{p}-via-#{i}"},
              "fingerprint" => "f#{i}"
            }

      # One notification per patient (Alertmanager grouped by heals_patient).
      for alert <- alerts do
        conn =
          Plug.Test.conn(:post, "/ingest/alertmanager", Jason.encode!(%{"alerts" => [alert]}))
          |> Map.put(:host, "localhost")
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.Conn.put_req_header("authorization", "Bearer " <> tok)
          |> Router.call([])

        assert %{"accepted" => 1} = Jason.decode!(conn.resp_body)
      end

      # One incident of its own, a second patient's fair share (1 / 1
      # holder), then its overflow: three under this principal.
      assert Registry.count_select(Healer.IncidentRegistry, [
               {{:_, :_, :"$1"}, [{:==, :"$1", "ingest:token-1"}], [true]}
             ]) == 3
    end

    test "made-up patient names can't open unbounded incidents: a global cap", %{
      patient: p,
      triage: triage
    } do
      open_now = Registry.count(Healer.IncidentRegistry)
      Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_total, open_now + 3))

      for i <- 1..10, do: {:ok, _} = Triage.ingest(signal("#{p}-made-up-#{i}", %{}))

      # Three new ones, then everything shares the global overflow incident.
      assert Registry.count(Healer.IncidentRegistry) == open_now + 4

      assert [{_pid, _}] =
               Registry.lookup(Healer.IncidentRegistry, {"heals.overflow", "heals-overflow"})

      # Each signal is still stored under its own patient.
      assert [_] =
               Healer.Repo.all(
                 from e in Healer.Incidents.SignalEvent, where: e.patient == ^"#{p}-made-up-10"
               )
    end
  end

  describe "how much of a signal's data is stored" do
    alias HealCore.Signal
    alias Healer.Incidents.SignalEvent
    import Ecto.Query

    defp stored(p), do: Repo.all(from e in SignalEvent, where: e.patient == ^p, select: e.data)

    defp bounded!(data) do
      assert byte_size(Jason.encode!(data)) <= 16_384
      assert count(Map.delete(data, "_truncated")) <= 512
      data
    end

    defp count(%{} = m), do: Enum.reduce(m, 0, fn {_, v}, n -> n + 1 + count(v) end)
    defp count(l) when is_list(l), do: Enum.reduce(l, 0, &(&2 + 1 + count(&1)))
    defp count(_), do: 0

    defp wide(n), do: Map.new(1..n, &{"k" <> String.pad_leading("#{&1}", 5, "0"), "v"})

    test "small data is stored as sent, with no marker", %{patient: p} do
      data = %{"a" => [1, 2, %{"b" => "c"}], "d" => true}
      {:ok, s} = Triage.normalize(signal(p, %{data: data}))
      assert s.data == data
    end

    test "a map keeps its first 65 keys in sorted order, and says what it dropped", %{patient: p} do
      {:ok, s} = Triage.normalize(signal(p, %{data: wide(1_000)}))
      kept = Map.delete(s.data, "_truncated")
      assert map_size(kept) == 65

      assert Enum.sort(Map.keys(kept)) ==
               wide(1_000) |> Map.keys() |> Enum.sort() |> Enum.take(65)

      assert %{"entries" => 935, "limits" => %{"entries" => 65}} = s.data["_truncated"]
      bounded!(s.data)
    end

    test "lists keep their first 65 items, and all of data at most 512 values", %{patient: p} do
      data = Map.new(1..64, &{"l#{&1}", Enum.to_list(1..1_000)})
      {:ok, s} = Triage.normalize(signal(p, %{data: data}))
      assert s.data["l1"] == Enum.to_list(1..65)
      assert s.data["_truncated"]["elements"] > 0 and s.data["_truncated"]["entries"] > 0
      bounded!(s.data)
    end

    test "a histogram with the most bounds (64) keeps all 65 buckets", %{patient: p} do
      bounds = Enum.map(1..64, &(&1 * 10.0))
      buckets = Enum.to_list(1..65)
      data = %{"bounds" => bounds, "buckets" => buckets, "count" => 2_145, "sum" => 1.0}
      {:ok, s} = Triage.normalize(signal(p, %{data: data}))
      assert s.data == data
      refute Map.has_key?(s.data, "_truncated")
    end

    test "the encoded data stays under 16 KiB, whatever the strings", %{patient: p} do
      data = Map.new(1..64, &{"s#{&1}", String.duplicate("x", 4_096)})
      {:ok, s} = Triage.normalize(signal(p, %{data: data}))
      assert map_size(s.data) > 2 and s.data["_truncated"]["bytes"] > 0
      bounded!(s.data)
    end

    test "the cut is the same for the same data, and the fingerprint ignores it", %{patient: p} do
      big = signal(p, %{data: wide(5_000)})
      small = signal(p, %{data: %{}})
      {:ok, a} = Triage.normalize(big)
      {:ok, b} = Triage.normalize(%{big | data: big.data |> Enum.shuffle() |> Map.new()})
      assert a.data == b.data
      assert Signal.fingerprint(a) == Signal.fingerprint(small)

      {:ok, id} = Triage.ingest(big)
      assert {:ok, ^id} = Triage.ingest(small)
    end

    test "strings and keys are cut by bytes, not graphemes; other keys and data kept or dropped",
         %{patient: p} do
      # One grapheme of 200 KB: a base character and combining marks.
      huge = "a" <> String.duplicate("\u0301", 100_000)
      {:ok, s} = Triage.normalize(signal(p, %{data: %{huge => huge, :n => 1, "v" => [huge]}}))
      [key] = s.data |> Map.keys() |> Enum.filter(&(is_binary(&1) and &1 != "v"))
      assert byte_size(key) <= 255 and String.valid?(key)
      assert byte_size(s.data[key]) <= 4_096 and String.valid?(s.data[key])
      assert s.data[:n] == 1
      bounded!(s.data)

      {:ok, s} = Triage.normalize(%{signal(p) | data: [1, 2]})
      assert s.data == %{}
    end

    test "a sender can't forge the marker", %{patient: p} do
      {:ok, s} = Triage.normalize(signal(p, %{data: %{"_truncated" => "no", "a" => 1}}))
      assert s.data == %{"a" => 1}
    end

    test "over the probe link", %{patient: p} do
      alias Healer.ProbeLink.Session
      alias Heals.V1

      {:cont, _, s} =
        Session.handle(
          %V1.ProbeMessage{
            body:
              {:hello,
               %V1.Hello{
                 probe_nonce: :crypto.strong_rand_bytes(16),
                 patient: p,
                 protocol_version: HealProtocol.version()
               }}
          },
          Session.new()
        )

      data = %{"many" => wide(2_000), "long" => List.duplicate(String.duplicate("y", 4_000), 200)}
      wire = HealProtocol.Convert.signal_to_wire(signal(p, %{data: data}))

      {:cont, [], s} =
        Session.handle(%V1.ProbeMessage{body: {:signals, %V1.SignalBatch{signals: [wire]}}}, s)

      assert s.accepted == 1
      Session.close(s)
      assert [stored] = stored(p)
      assert bounded!(stored)["_truncated"]["entries"] > 0
    end

    test "over HTTP ingest: Alertmanager labels and OTLP attributes", %{patient: p} do
      post = fn path, body ->
        Plug.Test.conn(:post, path, Jason.encode!(body))
        |> Map.put(:host, "localhost")
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Router.call([])
      end

      labels =
        Map.new(1..2_000, &{"l#{&1}", String.duplicate("v", 200)})
        |> Map.merge(%{"alertname" => "Wide", "heals_patient" => p})

      alert = %{
        "status" => "firing",
        "labels" => labels,
        "annotations" => Map.new(1..2_000, &{"a#{&1}", "x"}),
        "startsAt" => "2026-12-10T12:00:00Z",
        "fingerprint" => Enum.to_list(1..5_000)
      }

      conn = post.("/ingest/alertmanager", %{"alerts" => [alert]})
      assert %{"accepted" => 1} = Jason.decode!(conn.resp_body)

      res = %{"attributes" => [%{"key" => "service.name", "value" => %{"stringValue" => p}}]}

      log = %{
        "severityNumber" => 17,
        "severityText" => Map.new(1..2_000, &{"t#{&1}", String.duplicate("s", 100)}),
        "traceId" => List.duplicate(String.duplicate("t", 1_000), 2_000)
      }

      conn =
        post.("/v1/logs", %{
          "resourceLogs" => [%{"resource" => res, "scopeLogs" => [%{"logRecords" => [log]}]}]
        })

      assert %{"accepted" => 1} = Jason.decode!(conn.resp_body)

      assert [_, _] = rows = stored(p)
      for d <- rows, do: assert(bounded!(d)["_truncated"])
    end
  end
end
