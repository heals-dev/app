defmodule Healer.ProbeLink.SessionTest do
  use Healer.DataCase, async: false

  alias HealCore.Remedy
  alias Healer.Healing.{IntentLog, Treatment}
  alias Healer.Incidents
  alias Healer.Ingest.Throttle
  alias Healer.ProbeLink.{Codec, Session}
  alias HealProbe.Remedy.RestartChild
  alias HealProtocol.Convert
  alias Heals.V1

  @moduletag :capture_log

  defp msg(body), do: %V1.ProbeMessage{body: body}

  defp hello(patient, overrides \\ %{}) do
    {:ok, d} = Remedy.descriptor(RestartChild)

    msg(
      {:hello,
       struct!(
         %V1.Hello{
           probe_nonce: :crypto.strong_rand_bytes(16),
           patient: patient,
           probe_kind: "beam",
           probe_version: "0.1.0",
           protocol_version: HealProtocol.version(),
           remedies: [Convert.descriptor_to_wire(d)]
         },
         overrides
       )}
    )
  end

  defp ready(patient) do
    {:cont, [%V1.HealerMessage{body: {:welcome, _}}], s} =
      Session.handle(hello(patient), Session.new())

    s
  end

  defp batch(signals, dropped \\ 0, batch_id \\ 0),
    do:
      msg(
        {:signals,
         %V1.SignalBatch{
           signals: Enum.map(signals, &Convert.signal_to_wire/1),
           dropped: dropped,
           batch_id: batch_id
         }}
      )

  test "Hello gets a Welcome and registers the probe", %{patient: p} do
    {:cont, [%V1.HealerMessage{body: {:welcome, w}}], s} = Session.handle(hello(p), Session.new())

    assert w.session_id == s.session_id
    assert w.max_batch_size == 500
    assert w.heartbeat_seconds == 15
    assert w.protocol_version == HealProtocol.version()
    # The session keeps the names; the descriptors are kept once, in the registry.
    assert s.remedies == ["restart_child"]

    assert [{_, %{descriptors: [%{name: "restart_child"}]}}] =
             Registry.lookup(Healer.SessionRegistry, p)

    assert [{_, %{probe_kind: "beam", remedies: ["restart_child"]}}] =
             Registry.lookup(Healer.SessionRegistry, p)

    assert :ok = Session.close(s)
    assert Registry.lookup(Healer.SessionRegistry, p) == []
  end

  test "the session id starts with the hex of the probe's nonce and is fresh each time",
       %{patient: p} do
    nonce = :crypto.strong_rand_bytes(16)
    prefix = Base.encode16(nonce, case: :lower) <> "."

    {:cont, [%V1.HealerMessage{body: {:welcome, w}}], s} =
      Session.handle(hello(p, %{probe_nonce: nonce}), Session.new())

    assert String.starts_with?(w.session_id, prefix)
    assert byte_size(w.session_id) == 32 + 1 + 32
    Session.close(s)

    {:cont, [%V1.HealerMessage{body: {:welcome, w2}}], s2} =
      Session.handle(hello(p, %{probe_nonce: nonce}), Session.new())

    assert String.starts_with?(w2.session_id, prefix)
    assert w2.session_id != w.session_id
    Session.close(s2)
  end

  test "a Hello without a 16-byte probe nonce is refused", %{patient: p} do
    for nonce <- ["", "short", :crypto.strong_rand_bytes(17)] do
      assert {:halt, [%{body: {:refusal, %{reason: "missing_probe_nonce"}}}], _} =
               Session.handle(hello(p, %{probe_nonce: nonce}), Session.new())
    end
  end

  test "signals past the session's rate are rejected in the ack and never stored",
       %{patient: p} do
    cfg = Application.fetch_env!(:healer, :probe_link)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.merge(cfg, signals_per_second: 1, signals_burst: 3)
    )

    on_exit(fn -> Application.put_env(:healer, :probe_link, cfg) end)

    s = ready(p)
    signals = for i <- 1..5, do: signal(p, %{subject: "rate#{i}"})
    {:cont, [%{body: {:batch_ack, ack}}], s} = Session.handle(batch(signals, 0, 9), s)

    # Rejected for now: the probe is asked to send the batch again.
    assert %V1.BatchAck{batch_id: 9, accepted: 3, rejected: 2, retry: true} = ack
    assert s.rate_limited == 2
    assert length(Incidents.for_patient(p)) == 3

    # The bucket is empty: the next batch at once is rejected whole.
    {:cont, [%{body: {:batch_ack, ack2}}], _} =
      Session.handle(batch([signal(p, %{subject: "rate6"})], 0, 10), s)

    assert %V1.BatchAck{accepted: 0, rejected: 1} = ack2
  end

  test "one patient of a multi-patient probe can't take the whole signal bucket",
       %{patient: p} do
    cfg = Application.fetch_env!(:healer, :probe_link)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.merge(cfg,
        signals_per_second: 0.001,
        signals_burst: 10,
        patient_signals_per_second: 0.001,
        patient_signals_burst: 4,
        multi_patient_probes: %{"k8s" => :any}
      )
    )

    on_exit(fn -> Application.put_env(:healer, :probe_link, cfg) end)

    k8s = Session.new(nil, {:probe, "k8s"})
    {:cont, [%{body: {:welcome, w}}], flood} = Session.handle(hello("#{p}-flood"), k8s)
    {:cont, _, quiet} = Session.handle(hello("#{p}-quiet"), k8s)

    # The Welcome asks for batches within the patient's burst: a probe
    # resends a batch whole, so its tail past the burst would never count.
    assert w.max_batch_size == 4
    {:cont, [%{body: {:welcome, w}}], single} = Session.handle(hello(p), Session.new())
    assert w.max_batch_size == 10
    Session.close(single)
    many = for i <- 1..10, do: signal("#{p}-flood", %{subject: "f#{i}"})
    {:cont, [%{body: {:batch_ack, ack}}], _} = Session.handle(batch(many, 0, 1), flood)
    assert %V1.BatchAck{accepted: 4, rejected: 6, retry: true} = ack

    # The other patient still has room in the shared bucket.
    few = for i <- 1..3, do: signal("#{p}-quiet", %{subject: "q#{i}"})
    {:cont, [%{body: {:batch_ack, ack}}], _} = Session.handle(batch(few, 0, 2), quiet)
    assert %V1.BatchAck{accepted: 3, rejected: 0, retry: false} = ack

    Enum.each([flood, quiet], &Session.close/1)
  end

  test "a new or reconnected session shares the sender's bucket, it gets no fresh burst",
       %{patient: p} do
    cfg = Application.fetch_env!(:healer, :probe_link)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.merge(cfg, signals_per_second: 1, signals_burst: 3)
    )

    on_exit(fn -> Application.put_env(:healer, :probe_link, cfg) end)

    first = ready(p)
    signals = for i <- 1..3, do: signal(p, %{subject: "b#{i}"})
    {:cont, [%{body: {:batch_ack, ack}}], _} = Session.handle(batch(signals, 0, 1), first)
    assert %V1.BatchAck{accepted: 3, rejected: 0} = ack

    # A second stream alongside, and one after reconnecting: the bucket is empty.
    second = ready(p)
    Session.close(first)
    again = ready(p)

    for {s, n} <- [{second, 4}, {again, 5}] do
      {:cont, [%{body: {:batch_ack, ack}}], s} =
        Session.handle(batch([signal(p, %{subject: "b#{n}"})], 0, n), s)

      assert %V1.BatchAck{accepted: 0, rejected: 1} = ack
      assert s.rate_limited == 1
    end

    assert length(Incidents.for_patient(p)) == 3
  end

  test "a sender has at most max_sessions_per_sender sessions, for all its patients",
       %{patient: p} do
    cfg = Application.fetch_env!(:healer, :probe_link)

    Application.put_env(
      :healer,
      :probe_link,
      cfg
      |> Keyword.put(:max_sessions_per_sender, 2)
      |> Keyword.put(:multi_patient_probes, %{"k8s" => :any})
    )

    on_exit(fn -> Application.put_env(:healer, :probe_link, cfg) end)

    one = ready(p)
    two = ready(p)

    assert {:halt, [%{body: {:refusal, %{reason: "too_many_sessions"}}}], _} =
             Session.handle(hello(p), Session.new())

    # A closed session makes room again.
    Session.close(one)
    assert %{state: :ready} = ready(p)
    Session.close(two)

    # A multi-patient probe counts its sessions for every patient together.
    k8s = Session.new(nil, {:probe, "k8s"})
    {:cont, _, a} = Session.handle(hello("#{p}-a"), k8s)
    {:cont, _, b} = Session.handle(hello("#{p}-b"), k8s)

    assert {:halt, [%{body: {:refusal, %{reason: "too_many_sessions"}}}], _} =
             Session.handle(hello("#{p}-c"), k8s)

    Enum.each([a, b], &Session.close/1)
  end

  test "a single-patient certificate has at most max_sessions_per_patient sessions",
       %{patient: p} do
    with_probe_link(max_sessions_per_patient: 2, multi_patient_probes: %{"k8s" => :any})

    cert = fn -> Session.new(nil, {:patient, p}) end
    {:cont, _, one} = Session.handle(hello(p), cert.())
    {:cont, _, two} = Session.handle(hello(p), cert.())

    assert {:halt, [%{body: {:refusal, %{reason: "too_many_sessions"}}}], _} =
             Session.handle(hello(p), cert.())

    # A multi-patient probe keeps max_sessions_per_sender (default 1000).
    k8s = Session.new(nil, {:probe, "k8s"})

    opened =
      for i <- 1..3 do
        {:cont, _, s} = Session.handle(hello("#{p}-k#{i}"), k8s)
        s
      end

    Enum.each([one, two | opened], &Session.close/1)
  end

  test "a sender's sessions keep at most max_hello_bytes_per_sender of Hello data",
       %{patient: p} do
    {:ok, d} = Remedy.descriptor(RestartChild)
    wire = Convert.descriptor_to_wire(d)
    # About 40 KiB each: two fit in a 100 KB budget, a third doesn't.
    full = %{remedies: List.duplicate(%{wire | description: String.duplicate("x", 600)}, 64)}

    cfg = Application.fetch_env!(:healer, :probe_link)

    Application.put_env(
      :healer,
      :probe_link,
      cfg
      |> Keyword.put(:max_hello_bytes_per_sender, 100_000)
      |> Keyword.put(:multi_patient_probes, %{"k8s" => :any})
    )

    on_exit(fn -> Application.put_env(:healer, :probe_link, cfg) end)

    k8s = Session.new(nil, {:probe, "k8s"})
    {:cont, [%{body: {:welcome, _}}], a} = Session.handle(hello("#{p}-a", full), k8s)
    {:cont, [%{body: {:welcome, _}}], b} = Session.handle(hello("#{p}-b", full), k8s)

    assert {:halt, [%{body: {:refusal, %{reason: "hello_budget_exceeded"}}}], _} =
             Session.handle(hello("#{p}-c", full), k8s)

    assert Registry.lookup(Healer.SessionRegistry, "#{p}-c") == []

    # Small Hellos still fit; closing a session frees its share.
    {:cont, [%{body: {:welcome, _}}], c} = Session.handle(hello("#{p}-c"), k8s)
    Session.close(a)
    {:cont, [%{body: {:welcome, _}}], d} = Session.handle(hello("#{p}-d", full), k8s)

    Enum.each([b, c, d], &Session.close/1)
  end

  test "concurrent Hellos can't overrun max_sessions_per_sender", %{patient: p} do
    cfg = Application.fetch_env!(:healer, :probe_link)
    Application.put_env(:healer, :probe_link, Keyword.put(cfg, :max_sessions_per_sender, 2))
    on_exit(fn -> Application.put_env(:healer, :probe_link, cfg) end)

    {:ok, d} = Remedy.descriptor(RestartChild)
    # A full Hello: checking its remedies takes a while, which widens any gap
    # between counting the sender's sessions and registering this one.
    full = %{remedies: List.duplicate(Convert.descriptor_to_wire(d), 64)}

    # A race may not show every time, so run several, each its own sender.
    for round <- 1..10 do
      {open, verdicts} = race_hellos("#{p}-r#{round}", full, 100)
      assert open <= 2
      assert Enum.count(verdicts, &(&1 == :cont)) == open
    end
  end

  # n Hellos for one patient, each in its own process, as each stream is. They
  # start together and stay alive (keeping their sessions) until counted.
  defp race_hellos(patient, overrides, n) do
    test = self()
    gate = make_ref()

    pids =
      for _ <- 1..n do
        spawn_link(fn ->
          msg = hello(patient, overrides)

          receive do
            ^gate -> :ok
          end

          {verdict, _, _} = Session.handle(msg, Session.new())
          send(test, {:hello, self(), verdict})

          receive do
            :done -> :ok
          end
        end)
      end

    Enum.each(pids, &send(&1, gate))
    verdicts = for pid <- pids, do: receive(do: ({:hello, ^pid, v} -> v))
    open = length(Registry.lookup(Healer.SessionRegistry, patient))
    Enum.each(pids, &send(&1, :done))
    {open, verdicts}
  end

  test "a Hello is bounded before anything in it is kept", %{patient: p} do
    {:ok, d} = Remedy.descriptor(RestartChild)
    wire = Convert.descriptor_to_wire(d)
    big = %{wire | description: String.duplicate("x", 20_000)}
    # Each under the per-remedy bound, 64 of them over 64 KiB in all.
    wide = %{wire | description: String.duplicate("x", 1_100)}

    for overrides <- [
          %{remedies: List.duplicate(wire, 65)},
          %{remedies: [big]},
          %{remedies: List.duplicate(wide, 64)},
          %{queries: Enum.map(1..65, &"q#{&1}")},
          %{queries: [String.duplicate("q", 256)]},
          %{probe_kind: String.duplicate("k", 256)},
          %{probe_version: String.duplicate("v", 256)}
        ] do
      assert {:halt, [%{body: {:refusal, %{reason: "hello_too_large"}}}], _} =
               Session.handle(hello(p, overrides), Session.new())
    end

    assert {:halt, [%{body: {:refusal, %{reason: "hello_too_large"}}}], _} =
             Session.handle(hello(String.duplicate("p", 256)), Session.new())

    assert Registry.lookup(Healer.SessionRegistry, p) == []

    # At the bounds it is welcome.
    at_bounds = %{remedies: List.duplicate(wire, 64), queries: Enum.map(1..64, &"q#{&1}")}

    assert {:cont, [%{body: {:welcome, _}}], s} =
             Session.handle(hello(p, at_bounds), Session.new())

    Session.close(s)

    # And no probe-link message may be much larger than the 1 MiB batches
    # probes send (grpc's default is 2 GiB): 1.25 MiB.
    max = Application.fetch_env!(:grpc, :max_message_length)
    assert max <= 1_310_720

    # A probe's largest batch fits: 1 MiB of signals at their 64 KiB cap...
    big = signal(p, %{data: %{"pad" => String.duplicate("x", 65_000)}})
    wire = Convert.signal_to_wire(big)
    n = div(1024 * 1024, byte_size(V1.Signal.encode(wire)))
    batch = %V1.SignalBatch{signals: List.duplicate(wire, n), batch_id: 1, dropped: 99}
    assert byte_size(V1.ProbeMessage.encode(msg({:signals, batch}))) < max

    # ...or of the smallest signals, with framing for each.
    small = Convert.signal_to_wire(signal(p, %{subject: "s"}))
    n = div(1024 * 1024, byte_size(V1.Signal.encode(small)))
    batch = %V1.SignalBatch{signals: List.duplicate(small, n), batch_id: 1, dropped: 99}
    assert byte_size(V1.ProbeMessage.encode(msg({:signals, batch}))) < max
  end

  test "a Hello's version, vitals and unknown fields are bounded before the version is parsed",
       %{patient: p} do
    # 2 MiB of "." would split into 2 million parts: refused on its size.
    huge = String.duplicate(".", 2 * 1024 * 1024)

    for overrides <- [
          %{protocol_version: huge},
          %{protocol_version: HealProtocol.version() <> String.duplicate("0", 17)},
          %{vitals: [String.duplicate("v", 70_000)]},
          %{vitals: Enum.map(1..65, &"v#{&1}")},
          %{__unknown_fields__: [{99, 2, String.duplicate("u", 70_000)}]}
        ] do
      assert {:halt, [%{body: {:refusal, %{reason: "hello_too_large"}}}], _} =
               Session.handle(hello(p, overrides), Session.new())
    end

    assert Registry.lookup(Healer.SessionRegistry, p) == []
  end

  test "what a session keeps is copied out of the Hello's message", %{patient: p} do
    # A message of ~50 KB, decoded as a probe's would be: every string in it
    # longer than 64 bytes is a slice of the message.
    padding = Enum.map(1..50, fn i -> "v#{i}" <> String.duplicate("x", 1_000) end)
    long = fn c -> String.duplicate(c, 200) end

    {:hello, h} =
      hello(p, %{
        vitals: padding,
        probe_kind: long.("k"),
        probe_version: long.("v"),
        queries: [long.("q")]
      }).body

    raw = V1.ProbeMessage.encode(msg({:hello, h}))
    %V1.ProbeMessage{} = decoded = V1.ProbeMessage.decode(raw)
    {:hello, dh} = decoded.body
    assert :binary.referenced_byte_size(dh.probe_kind) >= byte_size(raw)

    {:cont, [%{body: {:welcome, _}}], s} = Session.handle(decoded, Session.new())

    [{_, entry}] = Registry.lookup(Healer.SessionRegistry, p)

    kept =
      [s.patient, entry.probe_kind, entry.probe_version | entry.queries] ++
        Enum.flat_map(entry.descriptors, fn d -> [d.name, d.description] end)

    for b <- kept, is_binary(b), byte_size(b) > 0 do
      assert :binary.referenced_byte_size(b) < 1_000, "#{String.slice(b, 0, 20)} pins the message"
    end

    Session.close(s)
  end

  test "a multi-patient probe is one sender for triage's per-sender cap", %{patient: p} do
    # Its own probe id: a sender's signal bucket and open incidents are
    # shared by every test that reports as it (other tests use "k8s"), so
    # with a shared id an earlier test could leave it short of 5 tokens.
    probe = "k8s-#{System.unique_integer([:positive])}"
    link = Application.fetch_env!(:healer, :probe_link)
    triage = Application.fetch_env!(:healer, :triage)

    Application.put_env(
      :healer,
      :probe_link,
      Keyword.put(link, :multi_patient_probes, %{probe => :any})
    )

    Application.put_env(:healer, :triage, Keyword.put(triage, :max_open_per_principal, 2))

    on_exit(fn ->
      Application.put_env(:healer, :probe_link, link)
      Application.put_env(:healer, :triage, triage)
    end)

    # One made-up patient per session: it opens 2, then one for each patient
    # holding none (below its fair share) until twice the cap (4), then its
    # own overflow.
    for i <- 1..5 do
      patient = "#{p}-made-up-#{i}"

      {:cont, [%{body: {:welcome, _}}], s} =
        Session.handle(hello(patient), Session.new(nil, {:probe, probe}))

      assert s.principal == "probe:" <> probe
      {:cont, [], _} = Session.handle(batch([signal(patient)]), s)
      Session.close(s)
    end

    by_probe =
      Registry.count_select(Healer.IncidentRegistry, [
        {{:_, :_, :"$1"}, [{:==, :"$1", "probe:" <> probe}], [true]}
      ])

    assert by_probe == 5
    assert Incidents.for_patient("#{p}-made-up-5") == []

    # A single-patient probe is its patient.
    assert Session.principal({:patient, p}, p) == "patient:" <> p
    # Without TLS nothing is proven: the Hello's patient, marked as such.
    assert Session.principal(:none, p) == "loopback:" <> p
  end

  test "anything before Hello is refused and closes the stream" do
    assert {:halt, [%V1.HealerMessage{body: {:refusal, %{reason: "expected_hello"}}}], _} =
             Session.handle(msg({:heartbeat, %V1.Heartbeat{}}), Session.new())

    assert :ok = Session.close(Session.new())
  end

  test "an incompatible protocol version is refused", %{patient: p} do
    assert {:halt,
            [%V1.HealerMessage{body: {:refusal, %{reason: "unsupported_protocol_version"}}}], _} =
             Session.handle(hello(p, %{protocol_version: "2.0"}), Session.new())
  end

  test "a probe older than 1.3 is refused: it wouldn't check a step's session", %{patient: p} do
    for v <- ["1.2", "1.0", ""] do
      assert {:halt,
              [%V1.HealerMessage{body: {:refusal, %{reason: "unsupported_protocol_version"}}}], _} =
               Session.handle(hello(p, %{protocol_version: v}), Session.new())
    end
  end

  test "a Hello without a patient, or with a bad remedy, is refused", %{patient: p} do
    assert {:halt, [%{body: {:refusal, %{reason: "missing_patient"}}}], _} =
             Session.handle(hello(""), Session.new())

    bad = %V1.RemedyDescriptor{name: "x", level: 9}

    assert {:halt, [%{body: {:refusal, %{reason: "invalid_remedy"}}}], _} =
             Session.handle(hello(p, %{remedies: [bad]}), Session.new())
  end

  test "a second Hello is refused", %{patient: p} do
    assert {:halt, [%{body: {:refusal, %{reason: "duplicate_hello"}}}], _} =
             Session.handle(hello(p), ready(p))
  end

  test "signals become incidents", %{patient: p} do
    s = ready(p)
    {:cont, [], s} = Session.handle(batch([signal(p), signal(p), signal(p, %{subject: "y"})]), s)

    assert s.accepted == 3
    assert length(Incidents.for_patient(p)) == 2
  end

  test "a probe can't report for another patient", %{patient: p} do
    s = ready(p)
    {:cont, [], s} = Session.handle(batch([signal("someone-else"), signal(p)]), s)

    assert s.accepted == 1
    assert s.rejected == 1
    assert Incidents.for_patient("someone-else") == []
  end

  test "malformed signals are rejected, not guessed", %{patient: p} do
    s = ready(p)
    bad = %{Convert.signal_to_wire(signal(p)) | type: "heals.signal.weather"}
    {:cont, [], s} = Session.handle(msg({:signals, %V1.SignalBatch{signals: [bad]}}), s)

    assert s.rejected == 1
    assert Incidents.for_patient(p) == []
  end

  test "oversized batches are cut to the maximum, and local drops are counted", %{patient: p} do
    triage = Application.fetch_env!(:healer, :triage)
    Application.put_env(:healer, :triage, Keyword.put(triage, :max_batch_size, 2))
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    s = ready(p)
    signals = for i <- 1..5, do: signal(p, %{subject: "s#{i}"})
    {:cont, [], s} = Session.handle(batch(signals, 7), s)

    assert s.accepted == 2
    assert s.rejected == 3
    assert s.reported_dropped == 7
  end

  test "a heartbeat is answered; results are accepted and ignored until Phase 2", %{patient: p} do
    s = ready(p)

    assert {:cont, [%{body: {:heartbeat, %V1.Heartbeat{at: %{}}}}], s} =
             Session.handle(msg({:heartbeat, %V1.Heartbeat{}}), s)

    assert {:cont, [%{body: {:result_ack, _}}], _} =
             Session.handle(msg({:treatment_result, %V1.TreatmentResult{}}), s)
  end

  defp with_probe_link(changes) do
    cfg = Application.fetch_env!(:healer, :probe_link)
    Application.put_env(:healer, :probe_link, Keyword.merge(cfg, changes))
    on_exit(fn -> Application.put_env(:healer, :probe_link, cfg) end)
  end

  test "every message takes from the sender's bucket: past it, dropped; kept up, closed",
       %{patient: p} do
    with_probe_link(messages_per_second: 0.001, messages_burst: 3)
    heartbeat = msg({:heartbeat, %V1.Heartbeat{}})
    s = ready(p)
    {:cont, [%{body: {:heartbeat, _}}], s} = Session.handle(heartbeat, s)
    {:cont, [%{body: {:heartbeat, _}}], s} = Session.handle(heartbeat, s)
    {:cont, [%{body: {:heartbeat, _}}], s} = Session.handle(heartbeat, s)

    # Past the bucket nothing is answered or acknowledged, whatever the type.
    {:cont, [], s} = Session.handle(heartbeat, s)
    {:cont, [], s} = Session.handle(batch([], 5, 42), s)
    {:cont, [], s} = Session.handle(msg({:treatment_result, %V1.TreatmentResult{}}), s)
    assert s.messages_dropped == 3
    assert s.reported_dropped == 0

    assert {:halt, [%{body: {:refusal, %V1.Refusal{reason: "too_many_messages"}}}], _} =
             Session.handle(heartbeat, s)
  end

  test "a sender's sessions share one message bucket", %{patient: p} do
    with_probe_link(messages_per_second: 0.001, messages_burst: 3)
    heartbeat = msg({:heartbeat, %V1.Heartbeat{}})
    a = ready(p)
    b = ready(p)

    a =
      Enum.reduce(1..3, a, fn _, a ->
        {:cont, [%{body: {:heartbeat, _}}], a} = Session.handle(heartbeat, a)
        a
      end)

    # The other session gets no fresh burst: the sender's bucket is empty.
    {:cont, [], b} = Session.handle(heartbeat, b)
    {:cont, [], _a} = Session.handle(heartbeat, a)
    assert b.messages_dropped == 1
  end

  test "a sender's overdraft is shared by its sessions: more sessions buy no more", %{
    patient: p
  } do
    with_probe_link(messages_per_second: 0.001, messages_burst: 3)
    heartbeat = msg({:heartbeat, %V1.Heartbeat{}})
    [a, b, c] = for _ <- 1..3, do: ready(p)

    a =
      Enum.reduce(1..3, a, fn _, a ->
        {:cont, [_], a} = Session.handle(heartbeat, a)
        a
      end)

    # Three over the rate in all, one on each session: the overdraft is
    # spent, and the next one, on any session, closes it.
    {:cont, [], a} = Session.handle(heartbeat, a)
    {:cont, [], b} = Session.handle(heartbeat, b)
    {:cont, [], _c} = Session.handle(heartbeat, c)

    assert {:halt, [%{body: {:refusal, %V1.Refusal{reason: "too_many_messages"}}}], _} =
             Session.handle(heartbeat, b)

    assert {:halt, _, _} = Session.handle(heartbeat, a)
  end

  test "a stream over the rate drops its next messages without asking the bucket" do
    with_probe_link(messages_per_second: 0.001, messages_burst: 1)
    principal = "probe:hold-#{System.unique_integer([:positive])}"

    bin =
      %V1.ProbeMessage{body: {:heartbeat, %V1.Heartbeat{}}}
      |> Codec.encode()
      |> IO.iodata_to_binary()

    task =
      Task.async(fn ->
        Codec.pace(principal)
        decode = fn -> Codec.decode(bin, V1.ProbeMessage) end

        %V1.ProbeMessage{body: {:heartbeat, _}} = decode.()
        first = Codec.paced()
        %V1.ProbeMessage{body: nil} = decode.()
        over = Codec.paced()
        :erlang.trace(self(), true, [:call])
        :erlang.trace_pattern({Throttle, :take, :_}, true, [:local])
        %V1.ProbeMessage{body: nil} = decode.()
        held = Codec.paced()
        :erlang.trace(self(), false, [:call])

        asked? =
          receive do
            {:trace, _, :call, {Throttle, :take, _}} -> true
          after
            100 -> false
          end

        {first, over, held, asked?}
      end)

    assert {:ok, :over, :held, false} = Task.await(task)
  end

  test "a sender's warnings are rate limited; the dropped ones are counted", %{patient: p} do
    with_probe_link(log_lines_per_second: 0.001, log_lines_burst: 2)
    s = ready(p)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        s =
          Enum.reduce(1..5, s, fn i, s ->
            {:cont, [], s} = Session.handle(batch([], i), s)
            s
          end)

        send(self(), {:session, s})
      end)

    assert_received {:session, s}
    assert length(Regex.scan(~r/signals locally/, log)) == 2
    assert s.logs_dropped == 3
    assert s.reported_dropped == 15
  end

  test "a signal that fails in triage is rejected without ending the session", %{patient: p} do
    triage = Application.fetch_env!(:healer, :triage)
    Application.put_env(:healer, :triage, Keyword.put(triage, :record_timeout_ms, 50))
    on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

    s = ready(p)
    {:cont, [], s} = Session.handle(batch([signal(p)]), s)

    [{pid, _}] =
      Registry.lookup(Healer.IncidentRegistry, {p, HealCore.Signal.fingerprint(signal(p))})

    :sys.suspend(pid)

    {:cont, [], s} = Session.handle(batch([signal(p), signal(p, %{subject: "other"})]), s)
    :sys.resume(pid)

    assert s.rejected == 1
    assert s.accepted == 2
  end

  describe "delivery acknowledgements" do
    test "a batch with an id is acknowledged once stored; without an id it isn't", %{patient: p} do
      s = ready(p)

      {:cont, [%{body: {:batch_ack, ack}}], s} =
        Session.handle(batch([signal(p), signal(p, %{subject: "y"})], 0, 7), s)

      assert %V1.BatchAck{batch_id: 7, accepted: 2, rejected: 0, retry: false} = ack
      assert length(Incidents.for_patient(p)) == 2
      assert {:cont, [], _} = Session.handle(batch([signal(p)]), s)
    end

    test "a redelivered batch is acknowledged again but counted once", %{patient: p} do
      s = ready(p)
      signals = [signal(p), signal(p)]
      {:cont, [%{body: {:batch_ack, _}}], s} = Session.handle(batch(signals, 0, 1), s)
      {:cont, [%{body: {:batch_ack, again}}], _} = Session.handle(batch(signals, 0, 1), s)

      assert %V1.BatchAck{batch_id: 1, retry: false} = again
      assert [%{signal_count: 2}] = Incidents.for_patient(p)
    end

    test "signals rejected for good are acknowledged without a retry", %{patient: p} do
      s = ready(p)
      bad = %{Convert.signal_to_wire(signal(p)) | type: "heals.signal.weather"}
      foreign = Convert.signal_to_wire(signal("someone-else"))
      body = {:signals, %V1.SignalBatch{signals: [bad, foreign], batch_id: 3}}

      assert {:cont, [%{body: {:batch_ack, %V1.BatchAck{rejected: 2, retry: false}}}], _} =
               Session.handle(msg(body), s)
    end

    test "a signal whose incident is unavailable asks the probe to retry", %{patient: p} do
      triage = Application.fetch_env!(:healer, :triage)
      Application.put_env(:healer, :triage, Keyword.put(triage, :record_timeout_ms, 50))
      on_exit(fn -> Application.put_env(:healer, :triage, triage) end)

      s = ready(p)
      {:cont, _, s} = Session.handle(batch([signal(p)]), s)

      [{pid, _}] =
        Registry.lookup(Healer.IncidentRegistry, {p, HealCore.Signal.fingerprint(signal(p))})

      :sys.suspend(pid)

      {:cont, [%{body: {:batch_ack, ack}}], _} =
        Session.handle(batch([signal(p), signal(p, %{subject: "other"})], 0, 9), s)

      :sys.resume(pid)
      assert %V1.BatchAck{batch_id: 9, accepted: 1, rejected: 1, retry: true} = ack
    end
  end

  # A decoded message with `n` unknown length-delimited fields (number 99).
  defp with_unknown(module, struct, n) do
    unknown = :binary.copy(<<0x9A, 0x06, 4, "junk">>, n)
    module.decode(module.encode(struct) <> unknown)
  end

  test "a treatment result is handed on once a step, small and its own, without unknown fields",
       %{patient: p} do
    s = ready(p)
    id = "t-#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.register(Healer.TreatmentRegistry, id, p)

    big =
      with_unknown(
        V1.TreatmentResult,
        %V1.TreatmentResult{
          treatment_id: id,
          step_index: 0,
          outcome: :OUTCOME_APPLIED,
          detail: String.duplicate("d", 100_000),
          undo_ref: String.duplicate("u", 10_000),
          duration_ms: 7
        },
        1_000
      )

    assert length(big.__unknown_fields__) == 1_000

    {:cont, [%{body: {:result_ack, _}}], s} = Session.handle(msg({:treatment_result, big}), s)
    sid = s.session_id
    assert_received {:treatment_result, ^sid, r}
    assert r.__unknown_fields__ == []
    assert %V1.TreatmentResult{treatment_id: ^id, step_index: 0, duration_ms: 7} = r
    assert byte_size(r.detail) <= 1024 and :binary.referenced_byte_size(r.detail) <= 1024
    assert byte_size(r.undo_ref) <= 256 and :binary.referenced_byte_size(r.undo_ref) <= 256

    # The same step again: not handed on. Another step: handed on.
    {:cont, [%{body: {:result_ack, _}}], s} = Session.handle(msg({:treatment_result, big}), s)
    refute_received {:treatment_result, _, _}

    {:cont, [%{body: {:result_ack, _}}], _} =
      Session.handle(msg({:treatment_result, %{big | step_index: 1000}}), s)

    assert_received {:treatment_result, ^sid, %V1.TreatmentResult{step_index: 1000}}
  end

  test "a 1.4 probe's result is acknowledged, a 1.3 probe's is not", %{patient: p} do
    id = "t-#{System.unique_integer([:positive])}"
    r = %V1.TreatmentResult{treatment_id: id, step_index: 3, outcome: :OUTCOME_APPLIED}

    assert {:cont, [%{body: {:result_ack, %V1.ResultAck{treatment_id: ^id, step_index: 3}}}], _} =
             Session.handle(msg({:treatment_result, r}), ready(p))

    {:cont, _, old} = Session.handle(hello(p, %{protocol_version: "1.3"}), Session.new())
    assert {:cont, [], _} = Session.handle(msg({:treatment_result, r}), old)
  end

  test "a result naming another session goes on as redelivered, with this session and sender",
       %{patient: p} do
    s = ready(p)
    id = "t-#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.register(Healer.TreatmentRegistry, id, p)

    r = %V1.TreatmentResult{
      treatment_id: id,
      step_index: 0,
      outcome: :OUTCOME_APPLIED,
      session_id: "earlier"
    }

    {:cont, [%{body: {:result_ack, _}}], s} = Session.handle(msg({:treatment_result, r}), s)
    sid = s.session_id
    principal = s.principal

    assert_received {:redelivered_result, ^sid, ^principal,
                     %V1.TreatmentResult{session_id: "earlier"}}

    # Naming this session, it is an ordinary result.
    {:cont, _, _} =
      Session.handle(msg({:treatment_result, %{r | step_index: 1, session_id: sid}}), s)

    assert_received {:treatment_result, ^sid, %V1.TreatmentResult{step_index: 1}}
  end

  test "a result for a treatment the healer lost in a restart is recorded, never acted on",
       %{patient: p} do
    t =
      Repo.insert!(%Treatment{
        patient: p,
        runbook: "lost",
        level: 2,
        steps: [%{"remedy" => "bump", "params" => %{}}],
        state: "interrupted",
        decision: "auto",
        session_id: "before-restart"
      })

    r = %V1.TreatmentResult{
      treatment_id: t.id,
      step_index: 0,
      outcome: :OUTCOME_APPLIED,
      undo_ref: "u-0",
      session_id: "before-restart"
    }

    # Acknowledged so the probe stops keeping it; recorded once.
    s = ready(p)
    {:cont, [%{body: {:result_ack, _}}], s} = Session.handle(msg({:treatment_result, r}), s)
    {:cont, [%{body: {:result_ack, _}}], _} = Session.handle(msg({:treatment_result, r}), s)

    assert [entry] =
             t.id
             |> IntentLog.for_treatment()
             |> Enum.filter(&(&1.event == "result_after_restart"))

    assert %{"step" => 0, "outcome" => "applied", "undo_ref" => "u-0"} = entry.data
    assert %{state: "interrupted", reason: reason} = Repo.get!(Treatment, t.id)
    assert reason =~ "step 0 applied"
  end

  test "a treatment result's evidence is handed on, rebuilt", %{patient: p} do
    s = ready(p)
    id = "t-#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.register(Healer.TreatmentRegistry, id, p)
    evidence = HealProtocol.JSON.to_struct(%{"workload" => "pod/web-1", "pods" => [%{"n" => 1}]})

    r = %V1.TreatmentResult{
      treatment_id: id,
      step_index: 0,
      outcome: :OUTCOME_APPLIED,
      evidence: evidence
    }

    {:cont, [%{body: {:result_ack, _}}], s} = Session.handle(msg({:treatment_result, r}), s)
    sid = s.session_id
    assert_received {:treatment_result, ^sid, got}

    assert HealProtocol.JSON.from_struct(got.evidence) == %{
             "workload" => "pod/web-1",
             "pods" => [%{"n" => 1.0}]
           }
  end

  test "a query's first answer is handed on, rebuilt without unknown fields; later ones aren't",
       %{patient: p} do
    s = ready(p)
    id = "q-#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.register(Healer.QueryRegistry, id, p)

    value =
      with_unknown(Google.Protobuf.Value, %Google.Protobuf.Value{kind: {:number_value, 1.0}}, 100)

    result = %Google.Protobuf.Struct{fields: %{"n" => value}}

    answer =
      with_unknown(V1.QueryResult, %V1.QueryResult{query_id: id, ok: true, error: "e"}, 1_000)

    answer = %{answer | result: result}

    {:cont, [], s} = Session.handle(msg({:query_result, answer}), s)
    assert_received {:query_result, ^id, r}
    assert r.__unknown_fields__ == []
    assert %Google.Protobuf.Struct{fields: %{"n" => n}} = r.result
    assert n == %Google.Protobuf.Value{kind: {:number_value, 1.0}}

    {:cont, [], _} = Session.handle(msg({:query_result, answer}), s)
    refute_received {:query_result, _, _}
  end
end
