defmodule HealProbe.CollectorTest do
  use ExUnit.Case, async: false

  alias HealProbe.{Collector, Signals, TelemetryRules}

  @moduletag :capture_log

  defp signal(i) do
    {:ok, s} = HealCore.Signal.new(patient: "p", kind: :crash, source: "w", subject: "s#{i}")
    s
  end

  defp start(sink, opts \\ []) do
    start_supervised!(
      {Collector,
       Keyword.merge([sink: sink, flush_ms: 60_000, batch_size: 3, max_buffer: 5], opts)}
    )
  end

  test "delivers in batches, oldest first" do
    test = self()

    start(fn s, d ->
      send(test, {:batch, Enum.map(s, & &1.subject), d})
      :ok
    end)

    for i <- 1..4, do: Collector.push(signal(i))
    assert_receive {:batch, ["s1", "s2", "s3"], 0}

    :ok = Collector.flush()
    assert_receive {:batch, ["s4"], 0}
    assert %{buffered: 0, sent: 4, dropped: 0} = Collector.stats()
  end

  test "a full buffer drops the oldest and reports the count with the next delivery" do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> {:error, :down} end)

    start(fn s, d ->
      Agent.get(agent, & &1)
      |> tap(fn r -> if r == :ok, do: send(test, {:batch, Enum.map(s, & &1.subject), d}) end)
    end)

    for i <- 1..8, do: Collector.push(signal(i))
    assert %{buffered: 5, dropped: 3, sent: 0, failed: failed} = Collector.stats()
    assert failed > 0

    Agent.update(agent, fn _ -> :ok end)
    :ok = Collector.flush()
    assert_receive {:batch, ["s4", "s5", "s6"], 3}
    assert_receive {:batch, ["s7", "s8"], 0}
    assert %{buffered: 0, dropped: 0, sent: 5} = Collector.stats()
  end

  test "the buffer is bounded by the signals' encoded bytes too; the oldest is dropped" do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> {:error, :down} end)
    {:ok, size} = signal(1) |> HealProbe.Clean.signal() |> HealProbe.Clean.wire_size()

    start(
      fn s, d ->
        Agent.get(agent, & &1)
        |> tap(fn r -> if r == :ok, do: send(test, {:batch, Enum.map(s, & &1.subject), d}) end)
      end,
      max_buffer: 100,
      max_buffer_bytes: 3 * size
    )

    for i <- 1..8, do: Collector.push(signal(i))
    buffered_bytes = 3 * size
    assert %{buffered: 3, buffered_bytes: ^buffered_bytes, dropped: 5} = Collector.stats()

    Agent.update(agent, fn _ -> :ok end)
    :ok = Collector.flush()
    assert_receive {:batch, ["s6", "s7", "s8"], 5}
    assert %{buffered: 0, buffered_bytes: 0} = Collector.stats()
  end

  test "a signal over 64 KiB encoded is dropped and counted as it arrives, never buffered" do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> {:error, :down} end)

    start(fn s, d ->
      Agent.get(agent, & &1)
      |> tap(fn r -> if r == :ok, do: send(test, {:batch, Enum.map(s, & &1.subject), d}) end)
    end)

    # Each string is within Clean's bounds; together they are ~80 KB.
    half = Map.new(1..40, &{"k#{&1}", String.duplicate("x", 1_000)})

    {:ok, big} =
      HealCore.Signal.new(
        patient: "p",
        kind: :crash,
        source: "w",
        subject: "big",
        data: %{"a" => half, "b" => half}
      )

    Collector.push(big)
    Collector.push(signal(1))
    assert %{buffered: 1, dropped: 1} = Collector.stats()

    Agent.update(agent, fn _ -> :ok end)
    :ok = Collector.flush()
    assert_receive {:batch, ["s1"], 1}
  end

  test "a sink that exits or raises is a failed delivery; the buffer is kept" do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> :exit end)

    start(fn s, d ->
      case Agent.get(agent, & &1) do
        :exit -> exit({:timeout, {GenServer, :call, []}})
        :raise -> raise "sink blew up"
        :ok -> tap(:ok, fn _ -> send(test, {:batch, Enum.map(s, & &1.subject), d}) end)
      end
    end)

    pid = Process.whereis(Collector)
    for i <- 1..2, do: Collector.push(signal(i))
    :ok = Collector.flush()
    Agent.update(agent, fn _ -> :raise end)
    :ok = Collector.flush()
    assert %{buffered: 2, failed: 2} = Collector.stats()
    assert Process.whereis(Collector) == pid

    Agent.update(agent, fn _ -> :ok end)
    :ok = Collector.flush()
    assert_receive {:batch, ["s1", "s2"], 0}
  end

  test "a stalled delivery doesn't let pushes pile up in the mailbox; they are counted" do
    test = self()

    # The first delivery stalls (a link that grants no window) until released.
    start(fn s, d ->
      send(test, {:batch, length(s), d})

      unless Process.get(:stalled) do
        Process.put(:stalled, true)
        send(test, :stalled)
        receive(do: (:go -> :ok))
      end

      :ok
    end)

    pid = Process.whereis(Collector)
    for i <- 1..3, do: Collector.push(signal(i))
    assert_receive :stalled
    for i <- 4..1_000, do: Collector.push(signal(i))

    # At most twice max_buffer pushes wait; the rest are dropped and counted.
    {:message_queue_len, waiting} = Process.info(pid, :message_queue_len)
    assert waiting <= 10

    send(pid, :go)
    :ok = Collector.flush()
    assert %{buffered: 0, dropped: 0} = Collector.stats()

    # Every signal is delivered or reported dropped, none lost uncounted.
    batches = collect_batches([])
    assert Enum.sum(Enum.map(batches, fn {n, d} -> n + d end)) == 1_000
  end

  defp collect_batches(acc) do
    receive do
      {:batch, n, d} -> collect_batches([{n, d} | acc])
    after
      0 -> acc
    end
  end

  defp same(subject, i) do
    {:ok, s} =
      HealCore.Signal.new(
        patient: "p",
        kind: :crash,
        source: "w",
        subject: subject,
        data: %{i: i}
      )

    s
  end

  # A sink that refuses until the agent says :ok, then reports each batch.
  defp held_sink(agent) do
    test = self()

    fn s, d ->
      r = Agent.get(agent, & &1)
      if r == :ok, do: send(test, {:batch, Enum.map(s, &{&1.subject, &1.data.i}), d})
      r
    end
  end

  describe "per fingerprint" do
    test "one fingerprint adds at most the limit per window; the rest are counted as dropped" do
      {:ok, agent} = Agent.start_link(fn -> {:error, :down} end)

      start(held_sink(agent),
        max_buffer: 100,
        fingerprint_limit: 3,
        fingerprint_window_ms: 60_000
      )

      for i <- 1..20, do: Collector.push(same("flood", i))
      Collector.push(same("other", 1))
      assert %{buffered: 4, dropped: 17} = Collector.stats()

      Agent.update(agent, fn _ -> :ok end)
      :ok = Collector.flush()
      assert_receive {:batch, [{"flood", 1}, {"flood", 2}, {"flood", 3}], 17}
      assert_receive {:batch, [{"other", 1}], 0}
    end

    test "the limit starts again in the next window" do
      {:ok, agent} = Agent.start_link(fn -> {:error, :down} end)
      start(held_sink(agent), max_buffer: 100, fingerprint_limit: 2, fingerprint_window_ms: 50)

      for i <- 1..5, do: Collector.push(same("flood", i))
      assert %{buffered: 2, dropped: 3} = Collector.stats()

      deadline = System.monotonic_time(:millisecond) + 10_000

      Stream.iterate(6, &(&1 + 1))
      |> Enum.find(fn i ->
        Collector.push(same("flood", i))
        Process.sleep(10)
        Collector.stats().buffered > 2 or System.monotonic_time(:millisecond) > deadline
      end)

      assert Collector.stats().buffered > 2
    end

    test "a full buffer drops from the fingerprint with the most signals before the oldest" do
      {:ok, agent} = Agent.start_link(fn -> {:error, :down} end)
      start(held_sink(agent), max_buffer: 5, batch_size: 10)

      Collector.push(same("a", 1))
      for i <- 1..3, do: Collector.push(same("b", i))
      Collector.push(same("c", 1))
      # Full: b's oldest goes, then b's next, never a's.
      Collector.push(same("d", 1))
      Collector.push(same("e", 1))
      assert %{buffered: 5, dropped: 2} = Collector.stats()

      Agent.update(agent, fn _ -> :ok end)
      :ok = Collector.flush()
      assert_receive {:batch, [{"a", 1}, {"b", 3}, {"c", 1}, {"d", 1}, {"e", 1}], 2}

      # All different now: the oldest goes.
      for s <- ~w(f g h i j k), do: Collector.push(same(s, 1))
      :ok = Collector.flush()
      assert_receive {:batch, [{"g", 1}, {"h", 1}, {"i", 1}, {"j", 1}, {"k", 1}], 1}
    end

    test "the fingerprints counted per window are bounded; past that, new ones share one count" do
      {:ok, agent} = Agent.start_link(fn -> {:error, :down} end)

      start(held_sink(agent),
        max_buffer: 5,
        batch_size: 10,
        fingerprint_limit: 2,
        fingerprint_window_ms: 60_000
      )

      # s1..s5 are counted alone; s6 and s7 share the overflow count, s8 is over it.
      for i <- 1..8, do: Collector.push(same("s#{i}", 1))
      assert %{buffered: 5, dropped: 3} = Collector.stats()

      Agent.update(agent, fn _ -> :ok end)
      :ok = Collector.flush()
      assert_receive {:batch, batch, 3}
      assert Enum.map(batch, &elem(&1, 0)) == ~w(s3 s4 s5 s6 s7)
    end
  end

  describe "per group (kind and subject: a supervisor, a telemetry rule)" do
    defp crash(source, subject) do
      {:ok, s} = HealCore.Signal.new(patient: "p", kind: :crash, source: source, subject: subject)
      s
    end

    defp sources_sink do
      test = self()

      fn s, d ->
        send(test, {:batch, Enum.map(s, &{&1.source, &1.subject}), d})
        :ok
      end
    end

    test "a supervisor adds at most group_limit fingerprints; the rest fold under one source" do
      start(sources_sink(),
        max_buffer: 100,
        batch_size: 100,
        fingerprint_limit: 2,
        group_limit: 3
      )

      for i <- 1..10, do: Collector.push(crash(~s("user-#{i}"), "Elixir.Rooms"))
      Collector.push(crash("Elixir.Billing.Worker", "Elixir.Billing"))
      :ok = Collector.flush()

      assert_receive {:batch, batch, 5}

      assert batch == [
               {~s("user-1"), "Elixir.Rooms"},
               {~s("user-2"), "Elixir.Rooms"},
               {~s("user-3"), "Elixir.Rooms"},
               {"heals.folded", "Elixir.Rooms"},
               {"heals.folded", "Elixir.Rooms"},
               {"Elixir.Billing.Worker", "Elixir.Billing"}
             ]
    end

    test "at most max_groups groups count; past that, a new one folds with no subject" do
      start(sources_sink(), max_buffer: 100, batch_size: 100, max_groups: 2)

      for i <- 1..4, do: Collector.push(crash("w", ~s("room-#{i}")))
      Collector.push(crash("w", ~s("room-1")))
      :ok = Collector.flush()

      assert_receive {:batch, batch, 0}

      assert batch == [
               {"w", ~s("room-1")},
               {"w", ~s("room-2")},
               {"heals.folded", nil},
               {"heals.folded", nil},
               {"w", ~s("room-1")}
             ]
    end

    test "the group limit starts again in the next group window" do
      start(sources_sink(), max_buffer: 100, batch_size: 100, group_limit: 1, group_window_ms: 50)

      Collector.push(crash("a", "S"))
      Collector.push(crash("b", "S"))
      Process.sleep(100)
      Collector.push(crash("c", "S"))
      :ok = Collector.flush()

      assert_receive {:batch, [{"a", "S"}, {"heals.folded", "S"}, {"c", "S"}], 0}
    end

    test "a full buffer drops from the supervisor with the most signals, not another's oldest" do
      {:ok, agent} = Agent.start_link(fn -> {:error, :down} end)
      test = self()

      start(
        fn s, d ->
          r = Agent.get(agent, & &1)
          if r == :ok, do: send(test, {:batch, Enum.map(s, &{&1.source, &1.subject}), d})
          r
        end,
        max_buffer: 5,
        batch_size: 10
      )

      Collector.push(crash("Elixir.Billing.Worker", "Elixir.Billing"))
      # Every room crash has a fingerprint of its own, under one supervisor.
      for i <- 1..6, do: Collector.push(crash(~s("room-#{i}"), "Elixir.Rooms"))
      assert %{buffered: 5, dropped: 2} = Collector.stats()

      Agent.update(agent, fn _ -> :ok end)
      :ok = Collector.flush()

      assert_receive {:batch, batch, 2}
      assert {"Elixir.Billing.Worker", "Elixir.Billing"} in batch
      assert Enum.map(tl(batch), &elem(&1, 0)) == Enum.map(3..6, &~s("room-#{&1}"))
    end
  end

  test "flushes on its timer" do
    test = self()

    start(
      fn s, d ->
        send(test, {:batch, length(s), d})
        :ok
      end,
      flush_ms: 20,
      batch_size: 100
    )

    Collector.push(signal(1))
    assert_receive {:batch, 1, 0}, 500
  end

  test "pushing without a running collector is a no-op" do
    assert :ok = Collector.push(signal(1))
  end

  describe "log event mapping" do
    test "ignores everything that isn't a supervisor report" do
      assert :ignore = Signals.from_log_event(%{msg: {:string, "hello"}, meta: %{}}, "p")

      assert :ignore =
               Signals.from_log_event(
                 %{msg: {:report, %{label: {:gen_server, :terminate}}}, meta: %{}},
                 "p"
               )

      assert :ignore = Signals.from_log_event(%{msg: {:report, :weird}, meta: %{}}, "p")
    end

    test "names and reasons are cut by bytes, not graphemes" do
      # One grapheme each: a base character and combining marks. An atom holds
      # at most 255 characters, which is 509 bytes here.
      atom = String.to_atom("a" <> String.duplicate("\u0301", 254))
      big = "a" <> String.duplicate("\u0301", 10_000)

      event = %{
        msg:
          {:report,
           %{
             label: {:supervisor, :child_terminated},
             report: [supervisor: {:local, S}, reason: atom, offender: [id: {big}]]
           }},
        meta: %{}
      }

      assert {:ok, s} = Signals.from_log_event(event, "p")
      assert byte_size(s.source) <= 100 and String.valid?(s.source)
      assert byte_size(s.data.reason) <= 200 and String.valid?(s.data.reason)
    end

    test "a supervisor shutting down for another reason is not a give-up" do
      event = %{
        msg:
          {:report,
           %{label: {:supervisor, :shutdown}, report: [supervisor: {:local, S}, reason: :normal]}},
        meta: %{}
      }

      assert :ignore = Signals.from_log_event(event, "p")
    end

    test "a temporary child killed or shut down on purpose is not a crash; a real error is" do
      report = fn reason, restart ->
        %{
          msg:
            {:report,
             %{
               label: {:supervisor, :child_terminated},
               report: [
                 supervisor: {:local, Tasks},
                 reason: reason,
                 offender: [id: :undefined, restart_type: restart]
               ]
             }},
          meta: %{}
        }
      end

      assert :ignore = Signals.from_log_event(report.(:killed, :temporary), "p")
      assert :ignore = Signals.from_log_event(report.(:shutdown, :temporary), "p")
      assert :ignore = Signals.from_log_event(report.({:shutdown, :timeout}, :temporary), "p")

      assert {:ok, %{source: "unnamed"}} =
               Signals.from_log_event(report.(%RuntimeError{message: "x"}, :temporary), "p")

      assert {:ok, _} = Signals.from_log_event(report.(:killed, :permanent), "p")
    end

    test "malformed reports are ignored, not crashed on" do
      for label <- [{:supervisor, :child_terminated}, {:supervisor, :shutdown}] do
        assert :ignore =
                 Signals.from_log_event(
                   %{msg: {:report, %{label: label, report: :nope}}, meta: %{}},
                   "p"
                 )
      end
    end

    test "unnamed and odd names stay stable; reasons are short" do
      report = [
        supervisor: self(),
        reason: {:badarg, [{M, :f, 1, []}]},
        offender: [id: {:worker, 7}, pid: self()]
      ]

      event = %{
        msg: {:report, [label: {:supervisor, :child_terminated}, report: report]},
        meta: %{time: 1_765_000_000_000_000}
      }

      assert {:ok, s} = Signals.from_log_event(event, "p")
      assert s.subject == "unnamed"
      assert s.source == "{:worker, 7}"
      assert s.data.reason == "badarg"
      assert s.at == DateTime.from_unix!(1_765_000_000_000_000, :microsecond)

      long = [supervisor: {:global, :g}, reason: String.duplicate("x", 500), offender: [id: nil]]

      {:ok, s} =
        Signals.from_log_event(
          %{msg: {:report, %{label: {:supervisor, :child_terminated}, report: long}}, meta: %{}},
          "p"
        )

      assert s.data.reason == "other"
      assert s.source == "unnamed"
      assert s.subject == "g"

      via = [supervisor: {:via, Registry, "named"}, reason: :killed, offender: [id: "child"]]

      {:ok, s} =
        Signals.from_log_event(
          %{msg: {:report, %{label: {:supervisor, :child_terminated}, report: via}}, meta: %{}},
          "p"
        )

      assert {s.subject, s.source, s.data.reason} == {~s("named"), ~s("child"), "killed"}

      bare = [supervisor: {:local, S}, reason: %RuntimeError{message: "m"}, offender: [id: :c]]

      {:ok, s} =
        Signals.from_log_event(
          %{msg: {:report, %{label: {:supervisor, :child_terminated}, report: bare}}, meta: %{}},
          "p"
        )

      assert s.data.reason == "RuntimeError"
    end

    test "text never gives the name of an atom, so a text id can't pose as a module" do
      crash = fn sup, id ->
        report = [supervisor: sup, reason: :boom, offender: [id: id]]

        {:ok, s} =
          Signals.from_log_event(
            %{
              msg: {:report, [label: {:supervisor, :child_terminated}, report: report]},
              meta: %{}
            },
            "p"
          )

        s
      end

      atom = crash.({:local, MyApp.Sup}, MyApp.Worker)
      text = crash.({:global, "Elixir.MyApp.Sup"}, "Elixir.MyApp.Worker")
      via = crash.({:via, Registry, "Elixir.MyApp.Sup"}, "")
      assert {atom.source, atom.subject} == {"Elixir.MyApp.Worker", "Elixir.MyApp.Sup"}
      assert {text.source, text.subject} == {~s("Elixir.MyApp.Worker"), ~s("Elixir.MyApp.Sup")}
      assert {via.source, via.subject} == {~s(""), ~s("Elixir.MyApp.Sup")}
      refute HealCore.Signal.fingerprint(atom) == HealCore.Signal.fingerprint(text)

      # An atom whose own text is quoted is written as inspect/1 writes it.
      quoted = crash.({:local, :"\"x\""}, :"\"y\"")
      assert {quoted.source, quoted.subject} == {~s(:"\\"y\\""), ~s(:"\\"x\\"")}
      assert crash.({:local, S}, "\"y\"").source == ~s(""y"")

      # Long text keeps both quotes within the name bound.
      long = crash.({:local, S}, String.duplicate("x", 500))
      assert byte_size(long.source) == 200 and String.ends_with?(long.source, "x\"")
    end

    test "no pid, ref or port inside any name: they never make fingerprints" do
      crash = fn sup, id ->
        report = [supervisor: sup, reason: :boom, offender: [id: id]]

        {:ok, s} =
          Signals.from_log_event(
            %{
              msg: {:report, [label: {:supervisor, :child_terminated}, report: report]},
              meta: %{}
            },
            "p"
          )

        s
      end

      [port, port2] = for _ <- 1..2, do: Port.open({:spawn, "true"}, [])
      on_exit(fn -> for p <- [port, port2], Port.info(p), do: Port.close(p) end)
      other = spawn(fn -> :ok end)

      for {sup, id} <- [
            {{self(), MyApp.Sup}, {:room, self()}},
            {{other, MyApp.Sup}, {:room, other}},
            {{:global, {:room, make_ref()}}, [port, %{at: make_ref()}]},
            {{:global, {:room, make_ref()}}, [port2, %{at: make_ref()}]}
          ] do
        s = crash.(sup, id)
        refute s.source =~ ~r/PID|Reference|Port/
        refute s.subject =~ ~r/PID|Reference|Port/
      end

      a = crash.({self(), MyApp.Sup}, {:room, self()})
      b = crash.({other, MyApp.Sup}, {:room, other})
      assert {a.source, a.subject} == {"{:room, :unnamed}", "Elixir.MyApp.Sup"}
      assert HealCore.Signal.fingerprint(a) == HealCore.Signal.fingerprint(b)

      # Improper lists, deep and wide terms are walked only as far as shown.
      assert crash.({:local, S}, [self() | self()]).source == "[:unnamed | :unnamed]"
      wide = crash.({:local, S}, Enum.to_list(1..1_000) |> List.to_tuple())
      assert wide.source == "{1, 2, 3, 4, 5, ...}"
      deep = Enum.reduce(1..50, self(), &{&1, &2})
      assert crash.({:local, S}, deep).source =~ "{50, {49,"
    end

    test "a child id or supervisor name with control characters still makes a signal, bounded" do
      report = [
        supervisor: {:local, :"sup\x1Fname"},
        reason: :boom,
        offender: [id: "user\x1Fid\n" <> String.duplicate("x", 500)]
      ]

      event = %{
        msg: {:report, [label: {:supervisor, :child_terminated}, report: report]},
        meta: %{}
      }

      assert {:ok, s} = Signals.from_log_event(event, "p")
      refute s.source =~ <<0x1F>>
      refute s.source =~ "\n"
      assert String.starts_with?(s.source, "\"user\uFFFDid\uFFFD")
      assert String.ends_with?(s.source, "\"")
      assert byte_size(s.source) <= 200
      assert s.subject == "sup\uFFFDname"

      gave_up = [
        supervisor: {:local, :"sup\x1Fname"},
        reason: :reached_max_restart_intensity,
        offender: [id: :"a\x1Fb"]
      ]

      event = %{msg: {:report, [label: {:supervisor, :shutdown}, report: gave_up]}, meta: %{}}
      assert {:ok, s} = Signals.from_log_event(event, "p")
      assert {s.source, s.data.last_child} == {"sup\uFFFDname", "a\uFFFDb"}
    end

    test "a report the probe can't make a signal of is counted as dropped" do
      start(fn _s, _ -> :ok end)
      before = Collector.stats().dropped

      report = [supervisor: {:local, :sup}, reason: :boom, offender: [id: :child]]

      event = %{
        msg: {:report, [label: {:supervisor, :child_terminated}, report: report]},
        meta: %{}
      }

      # A patient name HealCore.Signal refuses.
      assert :ok = HealProbe.LoggerHandler.log(event, %{config: %{patient: "p\x1F"}})

      assert Collector.stats().dropped == before + 1
      report_drops()
    end

    test "a crash reason leaves the app as its type only, never its data" do
      secret = "s3cret-token"

      reasons = [
        {{:bad_return_value, %{password: secret}}, "bad_return_value"},
        {{%KeyError{key: :token, term: %{token: secret}}, []}, "KeyError"},
        {%MatchError{term: {:ok, secret}}, "MatchError"},
        {{{:badmatch, secret}, [{M, :f, 1, []}]}, "badmatch"},
        {{:shutdown, {:token, secret}}, "shutdown"},
        {secret, "other"},
        {[secret], "other"},
        {{secret, :x}, "other"}
      ]

      for {reason, expected} <- reasons do
        report = [supervisor: {:local, S}, reason: reason, offender: [id: :c]]

        {:ok, s} =
          Signals.from_log_event(
            %{
              msg: {:report, %{label: {:supervisor, :child_terminated}, report: report}},
              meta: %{}
            },
            "p"
          )

        assert s.data.reason == expected
        refute inspect(s) =~ secret
      end
    end
  end

  describe "telemetry rules" do
    test "only matching events become signals, with scalar data only" do
      test = self()

      start(
        fn s, _ ->
          send(test, {:batch, s})
          :ok
        end,
        batch_size: 1
      )

      rule = %{
        event: [:shop, :charge],
        when: fn _m, meta -> meta.result == :timeout end,
        severity: :error
      }

      ids = TelemetryRules.attach([rule], "p")
      on_exit(fn -> TelemetryRules.detach(ids) end)

      :telemetry.execute([:shop, :charge], %{duration: 1200}, %{result: :ok})

      :telemetry.execute([:shop, :charge], %{duration: 1500}, %{
        1 => :x,
        result: :timeout,
        region: "eu-1",
        card: %{number: "4111"},
        note: String.duplicate("x", 200)
      })

      assert_receive {:batch, [s]}
      assert s.kind == :telemetry
      assert s.source == "shop.charge"
      assert s.subject == "rule-0"
      assert s.severity == :error
      assert s.data == %{"duration" => 1500, "result" => "timeout", "region" => "eu-1"}
      refute_receive {:batch, _}, 50
    end

    test "rules on one event have fingerprints of their own: one's flood doesn't drop the other's" do
      test = self()

      start(
        fn s, d ->
          send(test, {:batch, Enum.map(s, & &1.subject), d})
          :ok
        end,
        max_buffer: 100,
        batch_size: 100,
        fingerprint_window_ms: 60_000
      )

      rules = [
        %{event: [:shop, :pay], when: fn _m, meta -> meta.slow end},
        %{event: [:shop, :pay], when: fn _m, meta -> meta.failed end, severity: :critical},
        %{event: [:shop, :pay], when: fn _m, meta -> meta.failed end, name: :pay_failed}
      ]

      ids = TelemetryRules.attach(rules, "p")
      on_exit(fn -> TelemetryRules.detach(ids) end)

      for _ <- 1..50, do: :telemetry.execute([:shop, :pay], %{}, %{slow: true, failed: false})
      for i <- 1..3, do: :telemetry.execute([:shop, :pay], %{i: i}, %{slow: true, failed: true})

      :ok = Collector.flush()
      assert_receive {:batch, batch, dropped}
      counts = Enum.frequencies(batch)
      assert counts == %{"rule-0" => 10, "rule-1" => 3, "pay_failed" => 3}
      assert dropped == 43
    end

    test "two rules on one event with the same subject are refused" do
      rule = %{event: [:shop, :dup], when: fn _, _ -> true end}

      assert_raise ArgumentError, ~r/both "x"/, fn ->
        TelemetryRules.attach([Map.put(rule, :name, :x), Map.put(rule, :name, "x")], "p")
      end

      assert_raise ArgumentError, fn ->
        TelemetryRules.attach([rule, Map.put(rule, :name, "rule-0")], "p")
      end

      # The same name on different events is fine.
      ids =
        TelemetryRules.attach([%{rule | event: [:shop, :a]}, %{rule | event: [:shop, :b]}], "p")

      TelemetryRules.detach(ids)
    end

    test "an event that makes the rule raise is skipped; the rule stays attached" do
      test = self()

      start(
        fn s, _ ->
          send(test, {:batch, s})
          :ok
        end,
        batch_size: 1
      )

      # Raises on an event without :result in its metadata.
      rule = %{event: [:shop, :refund], when: fn _m, meta -> meta.result == :timeout end}
      ids = TelemetryRules.attach([rule], "p")
      on_exit(fn -> TelemetryRules.detach(ids) end)

      :telemetry.execute([:shop, :refund], %{}, %{})
      assert [_] = :telemetry.list_handlers([:shop, :refund])

      :telemetry.execute([:shop, :refund], %{}, %{result: :timeout})
      assert_receive {:batch, [%{source: "shop.refund"}]}
    end
  end

  test "a matching telemetry event that makes no valid signal is counted as dropped" do
    start(fn _s, _ -> :ok end)
    before = Collector.stats().dropped

    rule = %{event: [:shop, :void], when: fn _m, _meta -> true end}
    ids = TelemetryRules.attach([rule], "p\x1F")
    on_exit(fn -> TelemetryRules.detach(ids) end)

    :telemetry.execute([:shop, :void], %{}, %{})
    assert Collector.stats().dropped == before + 1
    report_drops()
  end

  # The count of drops is the node's (kept across collector restarts): a
  # delivery reports it, so later tests start from none.
  defp report_drops do
    Collector.push(signal(0))
    :ok = Collector.flush()
    assert Collector.stats().dropped == 0
  end

  test "with a patient but no healer, signals are collected and discarded" do
    start_supervised!({HealProbe, patient: "local-only", flush_ms: 10})
    {:ok, s} = HealCore.Signal.new(patient: "local-only", kind: :crash, source: "w")
    Collector.push(s)
    :ok = Collector.flush()
    assert %{sent: 1, buffered: 0} = Collector.stats()
    refute Process.whereis(HealProbe.Link)
  end

  test "installing the log handler twice is harmless" do
    assert {:ok, r1} = HealProbe.LoggerHandler.install("p")
    assert {:ok, _} = HealProbe.LoggerHandler.install("p")
    assert :ok = HealProbe.LoggerHandler.uninstall(r1)
  end
end
