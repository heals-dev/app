defmodule HealProbe.LinkBoundsTest do
  @moduledoc """
  The link's bounds and checks, driven directly: the session prefix, the
  Welcome deadline, plaintext name resolution, batch sizes and signal cleaning.
  """
  use ExUnit.Case, async: false

  alias HealCore.Signal
  alias HealProbe.{Clean, Link}
  alias HealProtocol.Convert
  alias Heals.V1

  @moduletag :capture_log

  @nonce <<7::128>>

  defp connecting(extra \\ %{}) do
    Map.merge(
      %{
        addr: "127.0.0.1:1",
        status: :connecting,
        channel: nil,
        stream: nil,
        reader: nil,
        session_id: nil,
        probe_nonce: @nonce,
        welcome_tag: nil,
        heartbeat_tag: nil,
        heartbeat_timer: nil,
        heartbeat_ms: 15_000,
        backoff: 10,
        pending: %{},
        resend: MapSet.new(),
        acks?: false
      },
      extra
    )
  end

  describe "the reader hands the healer's messages over one at a time" do
    defp ack(n), do: {:ok, %V1.HealerMessage{body: {:batch_ack, %V1.BatchAck{batch_id: n}}}}

    # The test process plays the link: it sees each handoff as a call.
    defp reader(replies, opts \\ []) do
      link = self()
      {pid, ref} = spawn_monitor(fn -> Link.forward(replies, link, opts) end)
      {pid, ref}
    end

    test "the next message waits until the link has taken the last one" do
      {_pid, ref} = reader(Enum.map(1..3, &ack/1))

      for n <- 1..3 do
        assert_receive {:"$gen_call", from, {:healer_message, {:batch_ack, %{batch_id: ^n}}}}
        # Nothing more is handed over until this one is answered.
        refute_receive {:"$gen_call", _, _}, 50
        GenServer.reply(from, :ok)
      end

      assert_receive {:DOWN, ^ref, :process, _, :normal}
    end

    test "a link that doesn't take a message in time ends the reader as a misbehaving peer" do
      {_pid, ref} = reader([ack(1), ack(2)], timeout: 100)
      assert_receive {:"$gen_call", _from, {:healer_message, _}}
      assert_receive {:DOWN, ^ref, :process, _, {:misbehaving_peer, :link_stalled}}, 1_000
      refute_received {:"$gen_call", _, {:healer_message, {:batch_ack, %{batch_id: 2}}}}
    end

    test "more messages a minute than the limit end the reader" do
      {_pid, ref} = reader(Enum.map(1..5, &ack/1), max_per_minute: 3)

      for _ <- 1..3 do
        assert_receive {:"$gen_call", from, {:healer_message, _}}
        GenServer.reply(from, :ok)
      end

      assert_receive {:DOWN, ^ref, :process, _, {:misbehaving_peer, :too_many_messages}}
      refute_received {:"$gen_call", _, _}
    end

    test "only the current connection's reader is heard" do
      s = connecting(%{status: :ready, reader: self(), pending: %{1 => :batch}})
      msg = {:healer_message, {:batch_ack, %V1.BatchAck{batch_id: 1}}}

      assert {:reply, :ok, %{pending: %{1 => :batch}}} =
               Link.handle_call(msg, {spawn(fn -> :ok end), make_ref()}, s)

      assert {:reply, :ok, %{pending: pending}} = Link.handle_call(msg, {self(), make_ref()}, s)
      assert pending == %{}
    end
  end

  describe "the session belongs to this connection" do
    test "a session id must start with the hex of this connection's nonce and a dot" do
      prefix = Base.encode16(@nonce, case: :lower)
      assert Link.own_session?(prefix <> ".abc", @nonce)
      refute Link.own_session?(prefix <> "abc", @nonce)
      refute Link.own_session?(Base.encode16(<<8::128>>, case: :lower) <> ".abc", @nonce)
      refute Link.own_session?("s-1", @nonce)
      refute Link.own_session?(prefix <> ".abc", nil)
      refute Link.own_session?(nil, @nonce)
    end

    test "a Welcome for another session drops the connection and reconnects" do
      w = %V1.Welcome{session_id: Base.encode16(<<8::128>>, case: :lower) <> ".x"}
      {:noreply, s} = Link.handle_info({:reply, {:welcome, w}}, connecting())

      assert s.status == :disconnected
      assert s.session_id == nil
      assert_receive {:connect, _}, 1_000
    end

    test "with no Welcome before the deadline the link reconnects; an old deadline is ignored" do
      tag = make_ref()
      s = connecting(%{welcome_tag: tag})

      assert {:noreply, ^s} = Link.handle_info({:welcome_deadline, make_ref()}, s)

      {:noreply, s2} = Link.handle_info({:welcome_deadline, tag}, s)
      assert s2.status == :disconnected
      assert_receive {:connect, _}, 1_000

      ready = %{s | status: :ready}
      assert {:noreply, ^ready} = Link.handle_info({:welcome_deadline, tag}, ready)
    end
  end

  describe "one reconnect chain" do
    defp stuck_partial do
      partial = Link.Inbound.partial_tracker()
      :atomics.put(partial, 2, System.monotonic_time(:millisecond) - 60_000)
      :atomics.put(partial, 1, 1)
      partial
    end

    test "a disconnect clears the incomplete-message tracker; a check left over does nothing" do
      partial = stuck_partial()
      tag = make_ref()
      s = connecting(%{welcome_tag: tag, inbound_partial: partial})

      {:noreply, s2} = Link.handle_info({:welcome_deadline, tag}, s)
      assert s2.inbound_partial == nil
      assert_receive {:connect, _}, 1_000

      # The check that was pending when the connection closed: no second
      # disconnect and reconnect, even if the tracker were still there.
      assert {:noreply, ^s2} = Link.handle_info({:partial_check, partial}, s2)
      stale = %{s2 | inbound_partial: partial}
      assert {:noreply, ^stale} = Link.handle_info({:partial_check, partial}, stale)
      refute_receive {:connect, _}, 300
    end

    test "a second failure replaces the pending reconnect timer; a stale one is ignored" do
      tag = make_ref()
      {:noreply, s2} = Link.handle_info({:welcome_deadline, tag}, connecting(%{welcome_tag: tag}))
      first = s2.connect_tag

      {:noreply, s3} =
        Link.handle_info({:welcome_deadline, tag}, %{s2 | status: :connecting, backoff: 10})

      assert s3.connect_tag != first
      current = s3.connect_tag
      assert_receive {:connect, ^current}, 1_000
      refute_receive {:connect, _}, 300

      assert {:noreply, ^s3} = Link.handle_info({:connect, first}, s3)
    end
  end

  describe "before the Welcome" do
    import ExUnit.CaptureLog

    test "anything but a Welcome or a Refusal drops the connection, unhandled" do
      envelope = %V1.SignedEnvelope{payload: "p"}

      for body <- [
            {:treatment, %V1.TreatmentRequest{}},
            {:treatment, %V1.TreatmentRequest{envelope: envelope}},
            {:query, %V1.Query{query_id: "q", name: "vm"}},
            {:batch_ack, %V1.BatchAck{batch_id: 1}},
            {:heartbeat, %V1.Heartbeat{}},
            nil
          ] do
        s = connecting(%{session_live: nil, pending: %{1 => :batch}, treatments: MapSet.new()})
        {:noreply, s} = Link.handle_info({:reply, body}, s)

        assert s.status == :disconnected
        assert s.pending == %{1 => :batch}
        assert_receive {:connect, _}, 1_000
        refute_received {:treatment_done, _}
      end
    end

    test "results that finish while disconnected are logged at most 10 times a minute" do
      s = connecting(%{status: :disconnected, refusal_logs: [], refusals_unlogged: 0})
      result = %V1.TreatmentResult{treatment_id: "t-late"}

      log =
        capture_log(fn ->
          s =
            Enum.reduce(1..50, s, fn _, s ->
              {:noreply, s} = Link.handle_info({:treatment_done, result}, s)
              s
            end)

          assert s.refusals_unlogged == 40
        end)

      assert length(String.split(log, "finished while disconnected")) - 1 == 10
    end

    test "a Welcome alone doesn't reset the backoff; a session that lasted a minute does" do
      w = %V1.Welcome{session_id: Base.encode16(@nonce, case: :lower) <> ".x"}
      reader = spawn(fn -> :ok end)
      s = connecting(%{session_live: nil, backoff: 8_000, reader: reader})

      {:noreply, ready} = Link.handle_info({:reply, {:welcome, w}}, s)
      assert ready.status == :ready
      assert ready.backoff == 8_000

      # The session ends at once: the backoff keeps growing.
      down = {:DOWN, make_ref(), :process, reader, :gone}
      {:noreply, gone} = Link.handle_info(down, ready)
      assert gone.status == :disconnected
      assert gone.backoff == 16_000

      # A session welcomed more than a minute ago starts again from 500 ms.
      lasted = %{ready | welcomed_at: ready.welcomed_at - 60_000}
      {:noreply, gone} = Link.handle_info(down, lasted)
      assert gone.backoff == 1_000
    end
  end

  describe "peer strings in logs" do
    import ExUnit.CaptureLog

    test "a refusal's reason and detail are quoted and bounded, so they can't forge lines" do
      forged = "no\n[error] heal_probe: forged line\r\n" <> String.duplicate("x", 5_000)
      refusal = %V1.Refusal{reason: forged, detail: forged}

      log =
        capture_log(fn ->
          assert {:noreply, %{status: :disconnected}} =
                   Link.handle_info({:reply, {:refusal, refusal}}, connecting())
        end)

      assert log =~ ~S|healer refused this probe: "no\n[error] heal_probe: forged line\r\n|
      refute log =~ "\n[error] heal_probe: forged"
      assert String.length(log) < 1_000
    end
  end

  describe "refused Hellos" do
    import ExUnit.CaptureLog

    test "are logged the first time and every 100th" do
      refusal = %V1.Refusal{reason: "nope"}

      log =
        capture_log(fn ->
          Enum.reduce(1..250, connecting(), fn _, s ->
            {:noreply, s} = Link.handle_info({:reply, {:refusal, refusal}}, s)
            %{s | status: :connecting}
          end)
        end)

      assert length(String.split(log, "healer refused this probe")) - 1 == 3
    end
  end

  describe "plaintext only to loopback, after resolving" do
    test "a name is dialled at the loopback address it resolves to" do
      to = fn ips -> fn _host -> ips end end

      assert {:ok, "127.0.0.1:7443"} =
               Link.plaintext_target("healer.test:7443", to.([{127, 0, 0, 1}]))

      assert {:ok, "[::1]:7443"} =
               Link.plaintext_target("healer.test:7443", to.([{0, 0, 0, 0, 0, 0, 0, 1}]))

      assert :error = Link.plaintext_target("healer.test:7443", to.([{10, 0, 0, 1}]))

      assert :error =
               Link.plaintext_target("healer.test:7443", to.([{127, 0, 0, 1}, {10, 0, 0, 1}]))

      assert :error = Link.plaintext_target("healer.test:7443", to.([]))
      assert {:ok, "127.0.0.2:1"} = Link.plaintext_target("127.0.0.2:1", to.([{10, 0, 0, 1}]))
      assert :error = Link.plaintext_target("10.0.0.1:1", to.([{127, 0, 0, 1}]))
    end

    test "a name resolving off loopback is refused at start" do
      Process.flag(:trap_exit, true)

      assert {:stop, {:plaintext_needs_loopback, "localhost:7443"}} =
               Link.init(
                 patient: "p",
                 healer: "localhost:7443",
                 insecure_loopback: true,
                 resolver: fn _ -> [{10, 0, 0, 1}] end
               )

      assert {:ok, s} =
               Link.init(
                 patient: "p",
                 healer: "localhost:7443",
                 insecure_loopback: true,
                 resolver: fn _ -> [{127, 0, 0, 1}] end
               )

      assert s.addr == "127.0.0.1:7443"
      assert_receive {:connect, _}, 1_000
    end

    test "grpc's message limit is 2 MiB unless the app set its own" do
      previous = Application.get_env(:grpc, :max_message_length)
      Application.delete_env(:grpc, :max_message_length)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:grpc, :max_message_length, previous),
          else: Application.delete_env(:grpc, :max_message_length)
      end)

      Process.flag(:trap_exit, true)
      {:ok, _} = Link.init(patient: "p", healer: "127.0.0.1:1", insecure_loopback: true)
      assert Application.get_env(:grpc, :max_message_length) == 2 * 1024 * 1024

      Application.put_env(:grpc, :max_message_length, 1234)
      {:ok, _} = Link.init(patient: "p", healer: "127.0.0.1:1", insecure_loopback: true)
      assert Application.get_env(:grpc, :max_message_length) == 1234
    end
  end

  describe "batch sizes" do
    test "batches are cut at 1 MiB, and there is always one batch" do
      mib = 1024 * 1024
      assert Link.chunk([]) == [[]]
      assert Link.chunk([{:a, 10}, {:b, 10}]) == [[:a, :b]]
      assert Link.chunk([{:a, 600_000}, {:b, 600_000}, {:c, 10}]) == [[:a], [:b, :c]]
      assert Link.chunk([{:a, mib}, {:b, 1}]) == [[:a], [:b]]
    end
  end

  describe "sending" do
    defp sendable(extra) do
      Map.merge(
        connecting(%{
          status: :ready,
          stream: :broken,
          lost: 0,
          next_batch: 1,
          max_pending: 4
        }),
        extra
      )
    end

    defp raw(id, data) do
      {:ok, s} =
        Signal.new(%{
          id: id,
          patient: "p",
          kind: :telemetry,
          source: "s",
          at: DateTime.utc_now(),
          data: data
        })

      s
    end

    test "signals too large or unencodable are dropped and counted; the batch is kept for an ack" do
      ok = raw("ok", %{"n" => 1})
      huge = raw("huge", %{"blob" => String.duplicate("x", 70 * 1024)})
      bad = raw("bad", %{"b" => <<0xFF>>})

      {:reply, :ok, s} =
        Link.handle_call({:send, [ok, huge, bad], 3}, self(), sendable(%{acks?: true}))

      # The broken stream disconnected the link; the batch waits for a resend.
      assert s.status == :disconnected

      assert [%V1.SignalBatch{batch_id: 1, dropped: 5, signals: [%{id: "ok"}]}] =
               Map.values(s.pending)

      assert_receive {:connect, _}, 1_000
    end

    # The healer grants no HTTP/2 window: grpc's send times out and exits.
    defp stalled do
      %{__interface__: %{send_request: fn _stream, _req, _opts -> exit({:timeout, :send}) end}}
    end

    test "a send that exits is a lost connection, never a crash of the link" do
      ok = raw("ok", %{"n" => 1})

      {:reply, :ok, s} =
        Link.handle_call({:send, [ok], 0}, self(), sendable(%{acks?: true, stream: stalled()}))

      assert s.status == :disconnected
      assert [%V1.SignalBatch{batch_id: 1}] = Map.values(s.pending)
      assert_receive {:connect, _}, 1_000

      ready = sendable(%{stream: stalled(), heartbeat_tag: :hb})
      assert {:noreply, %{status: :disconnected}} = Link.handle_info({:heartbeat, :hb}, ready)

      assert {:noreply, %{status: :disconnected}} =
               Link.handle_info(
                 {:treatment_done, %V1.TreatmentResult{}},
                 sendable(%{stream: stalled()})
               )
    end

    test "a batch is sent at most 5 times, then given up and counted lost" do
      test = self()

      counting = %{
        __interface__: %{
          send_request: fn stream, %V1.ProbeMessage{body: body}, _opts ->
            with {:signals, b} <- body, do: send(test, {:sent, b.batch_id})
            stream
          end
        }
      }

      ok = raw("ok", %{"n" => 1})

      {:reply, :ok, s} =
        Link.handle_call(
          {:send, [ok], 0},
          self(),
          sendable(%{acks?: true, stream: counting, heartbeat_tag: :hb})
        )

      assert_receive {:sent, 1}

      s =
        Enum.reduce(1..6, s, fn _, s ->
          {:noreply, s} =
            Link.handle_info({:reply, {:batch_ack, %V1.BatchAck{batch_id: 1, retry: true}}}, s)

          {:noreply, s} = Link.handle_info({:heartbeat, :hb}, s)
          s
        end)

      for _ <- 1..4, do: assert_receive({:sent, 1})
      refute_receive {:sent, 1}, 50
      assert s.pending == %{}
      assert s.lost == 1
    end

    test "pending batches are bounded by their encoded bytes too; the oldest is given up" do
      sent = %{__interface__: %{send_request: fn stream, _req, _opts -> stream end}}
      signals = for i <- 1..5, do: raw("s#{i}", %{"blob" => String.duplicate("x", 1_000)})
      {:ok, size} = Clean.wire_size(hd(signals))

      s =
        sendable(%{acks?: true, stream: sent, max_pending: 64, max_pending_bytes: 3 * size})

      s =
        Enum.reduce(signals, s, fn signal, s ->
          {:reply, :ok, s} = Link.handle_call({:send, [signal], 0}, self(), s)
          s
        end)

      assert s.pending |> Map.keys() |> Enum.sort() == [3, 4, 5]
      # Batch 1's signal went out as dropped in batch 5; batch 2's goes next.
      assert s.pending[5].dropped == 1
      assert s.lost == 1
      assert map_size(s.pending_bytes) == 3
    end

    test "a link that doesn't answer send_batch in time is an error, not an exit" do
      {:ok, stuck} = Agent.start_link(fn -> :ok end)
      Process.register(stuck, Link)
      on_exit(fn -> if Process.alive?(stuck), do: Process.unregister(Link) end)
      :sys.suspend(stuck)

      assert {:error, :timeout} = Link.send_batch([], 0, 50)
    end

    test "without acks a failed send counts its signals as lost, for the next batch" do
      ok = raw("ok", %{"n" => 1})
      {:reply, {:error, _}, s} = Link.handle_call({:send, [ok], 2}, self(), sendable(%{}))

      assert s.lost == 3
      assert_receive {:connect, _}, 1_000
    end
  end

  describe "signals are made safe to send" do
    defp signal(attrs) do
      {:ok, s} =
        Signal.new(
          Map.merge(
            %{
              id: "sig-1",
              patient: "p",
              kind: :telemetry,
              source: "src",
              at: DateTime.utc_now()
            },
            attrs
          )
        )

      s
    end

    test "NUL becomes U+FFFD, as in the SDKs" do
      clean = Clean.signal(signal(%{source: "a\0b", data: %{"k\0" => "v\0"}}))
      assert clean.source == "a�b"
      assert clean.data == %{"k�" => "v�"}
    end

    test "invalid UTF-8 becomes U+FFFD, and the signal encodes" do
      bad = <<"ok", 0xFF, 0xFE, "x">>
      raw = signal(%{source: bad, subject: bad, data: %{"k" => bad, bad => [bad, %{"n" => bad}]}})

      assert_raise Protobuf.EncodeError, fn ->
        raw |> Convert.signal_to_wire() |> Protobuf.encode()
      end

      clean = Clean.signal(raw)
      assert String.valid?(clean.source) and String.valid?(clean.subject)
      assert clean.source == "ok��x"
      assert is_binary(clean |> Convert.signal_to_wire() |> Protobuf.encode())
    end

    test "strings, depth and entries are bounded; atoms stay atoms" do
      long = String.duplicate("a", 5_000)
      deep = Enum.reduce(1..20, %{"leaf" => 1}, fn i, acc -> %{"l#{i}" => acc} end)
      wide = Map.new(1..200, &{"k#{&1}", &1})

      clean =
        Clean.signal(
          signal(%{source: :"Elixir.Mod", data: %{reason: long, deep: deep, wide: wide}})
        )

      assert clean.source == :"Elixir.Mod"
      assert String.length(clean.data.reason) == 1_000
      assert map_size(clean.data.wide) == 64
      assert depth(clean.data.deep) <= 8
    end

    test "strings are cut by bytes, not graphemes, and never split a character" do
      # One grapheme of 20 KB: a base character and combining marks.
      big = "a" <> String.duplicate("\u0301", 10_000)

      clean =
        Clean.signal(signal(%{source: big, subject: big, data: %{big => big, "l" => [big]}}))

      assert byte_size(clean.source) <= 200 and byte_size(clean.subject) <= 200
      [key] = clean.data |> Map.keys() |> Enum.reject(&(&1 == "l"))
      assert byte_size(key) <= 200 and String.valid?(key)
      assert byte_size(clean.data[key]) <= 1_000 and String.valid?(clean.data[key])
      assert Clean.sendable?(clean)

      # "é" is 2 bytes, "€" 3: a cut inside one backs off to its start.
      assert Clean.text("aé", 2) == "a"
      assert Clean.text("a€b", 4) == "a€"
      assert Clean.text(<<"x", 0xFF>>, 10) == "x\uFFFD"
      assert byte_size(Clean.quoted(big)) < 1_000
    end

    test "keys and values of any term become bounded text" do
      clean =
        Clean.signal(
          signal(%{
            subject: :sub,
            data: %{
              1 => {:a, :tuple},
              "atom" => :value,
              "pid" => self(),
              "list" => Enum.reduce(1..12, [1], fn _, acc -> [acc] end),
              "deep" => Enum.reduce(1..12, %{}, fn i, acc -> %{"d#{i}" => acc} end)
            }
          })
        )

      assert clean.subject == :sub
      assert clean.data["1"] == "{:a, :tuple}"
      assert clean.data["atom"] == "value"
      assert clean.data["pid"] =~ "#PID<"
      assert is_list(clean.data["list"])
      assert is_binary(clean |> Convert.signal_to_wire() |> Protobuf.encode())
    end

    defp depth(m) when is_map(m) and map_size(m) > 0,
      do: 1 + (m |> Map.values() |> Enum.map(&depth/1) |> Enum.max())

    defp depth(_), do: 0
  end
end
