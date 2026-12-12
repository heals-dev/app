defmodule HealProbe.LinkInboundTest do
  @moduledoc """
  What the healer sends below the link's reader: each message is checked on
  the wire before it is decoded, and what is decoded but not yet taken is
  bounded. Against grpc's own stream response process, and end to end against
  a fake healer.
  """
  use ExUnit.Case, async: false

  alias GRPC.Client.Adapters.Mint.StreamResponseProcess
  alias HealProbe.Link
  alias HealProbe.Link.Inbound
  alias Heals.V1

  @moduletag :capture_log
  @port 17_544

  # Sends `{:raw, bytes}` as they are, anything else as protobuf.
  defmodule RawCodec do
    @moduledoc false
    alias GRPC.Codec.Proto
    def name, do: "proto"
    def encode(msg, opts \\ [])
    def encode({:raw, bin}, _opts), do: bin
    def encode(msg, opts), do: Proto.encode(msg, opts)
    def decode(bin, mod), do: Proto.decode(bin, mod)
  end

  # A healer that tells the test about each Hello, then sends what the test
  # asks it to.
  defmodule FakeHealer do
    @moduledoc false
    use GRPC.Server, service: Heals.V1.ProbeLink.Service, codecs: [RawCodec]

    def connect(requests, stream) do
      test = :persistent_term.get({__MODULE__, :test})

      Enum.each(requests, fn
        %V1.ProbeMessage{body: {:hello, hello}} ->
          send(test, {:hello, self(), hello})
          serve(stream)

        _ ->
          :ok
      end)
    end

    defp serve(stream) do
      receive do
        {:send, replies} ->
          Enum.each(replies, &GRPC.Server.send_reply(stream, &1))
          serve(stream)
      end
    end
  end

  defp frame(bin), do: <<0, byte_size(bin)::32>> <> bin

  defp heartbeat,
    do: V1.HealerMessage.encode(%V1.HealerMessage{body: {:heartbeat, %V1.Heartbeat{}}})

  defp response_process do
    stream = %{response_mod: V1.HealerMessage, codec: Inbound, accepted_compressors: []}
    {:ok, pid} = GenServer.start(StreamResponseProcess, {stream, false})
    ref = Process.monitor(pid)
    {pid, ref}
  end

  describe "in grpc's stream response process" do
    test "a message that repeats a singular field stops it undecoded" do
      {pid, ref} = response_process()
      welcome = V1.HealerMessage.encode(%V1.HealerMessage{body: {:welcome, %V1.Welcome{}}})

      assert {:error, {:shutdown, {:misbehaving_peer, why}}} =
               StreamResponseProcess.consume(pid, :data, frame(welcome <> welcome))

      assert why =~ "repeats a singular field (1)"
      assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, {:misbehaving_peer, _}}}
    end

    test "at most 64 messages wait to be taken; a taken one makes room" do
      {pid, ref} = response_process()

      for _ <- 1..64,
          do: assert(:ok = StreamResponseProcess.consume(pid, :data, frame(heartbeat())))

      # Taking (and releasing) one makes room for one more.
      [{:ok, %Inbound{message: %V1.HealerMessage{body: {:heartbeat, _}}} = first}] =
        pid |> StreamResponseProcess.build_stream(false) |> Enum.take(1)

      Inbound.release(first)
      assert :ok = StreamResponseProcess.consume(pid, :data, frame(heartbeat()))

      assert {:error, {:shutdown, {:misbehaving_peer, :inbound_backlog}}} =
               StreamResponseProcess.consume(pid, :data, frame(heartbeat()))

      assert_receive {:DOWN, ^ref, :process, ^pid,
                      {:shutdown, {:misbehaving_peer, :inbound_backlog}}}
    end

    test "a message over 64 KiB stops it undecoded" do
      {pid, ref} = response_process()

      big = fn n ->
        V1.HealerMessage.encode(%V1.HealerMessage{
          body: {:refusal, %V1.Refusal{detail: String.duplicate("x", n)}}
        })
      end

      assert byte_size(big.(65_000)) <= 64 * 1024
      assert :ok = StreamResponseProcess.consume(pid, :data, frame(big.(65_000)))

      assert {:error, {:shutdown, {:misbehaving_peer, :message_too_large}}} =
               StreamResponseProcess.consume(pid, :data, frame(big.(64 * 1024)))

      assert_receive {:DOWN, ^ref, :process, ^pid, _}
    end

    test "at most 1 MiB waits to be taken" do
      {pid, ref} = response_process()

      big = fn n ->
        V1.HealerMessage.encode(%V1.HealerMessage{
          body: {:refusal, %V1.Refusal{detail: String.duplicate("x", n)}}
        })
      end

      for _ <- 1..16,
          do: assert(:ok = StreamResponseProcess.consume(pid, :data, frame(big.(65_000))))

      assert {:error, {:shutdown, {:misbehaving_peer, :inbound_backlog}}} =
               StreamResponseProcess.consume(pid, :data, frame(big.(65_000)))

      assert_receive {:DOWN, ^ref, :process, ^pid, _}
    end

    test "a declared length over 64 KiB stops it at the prefix, before the body comes" do
      {pid, ref} = response_process()
      partial = Inbound.partial_tracker()
      assert :ok = Inbound.watch(pid, partial)

      # A whole message first, then the next one's prefix split over frames.
      assert :ok = StreamResponseProcess.consume(pid, :data, frame(heartbeat()))
      assert :ok = StreamResponseProcess.consume(pid, :data, <<0, 0, 1>>)

      assert {:error, {:shutdown, {:misbehaving_peer, :message_too_large}}} =
               StreamResponseProcess.consume(pid, :data, <<0, 1, 0xAB>>)

      assert_receive {:DOWN, ^ref, :process, ^pid,
                      {:shutdown, {:misbehaving_peer, :message_too_large}}}
    end

    test "a message of 64 KiB still passes the prefix check" do
      {pid, _ref} = response_process()
      assert :ok = Inbound.watch(pid, Inbound.partial_tracker())
      assert :ok = StreamResponseProcess.consume(pid, :data, <<0, 64 * 1024::32>>)
      assert Process.alive?(pid)
    end

    test "bytes that came before the watch count: the framing is read from grpc's buffer" do
      {pid, ref} = response_process()
      # Half a prefix is in grpc's buffer already.
      assert :ok = StreamResponseProcess.consume(pid, :data, <<0, 0, 2>>)
      assert :ok = Inbound.watch(pid, Inbound.partial_tracker())

      assert {:error, {:shutdown, {:misbehaving_peer, :message_too_large}}} =
               StreamResponseProcess.consume(pid, :data, <<0, 0>>)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}
    end

    test "a declared length over 64 KiB already in grpc's buffer stops it when the watch begins" do
      {pid, ref} = response_process()
      # A whole prefix declaring 128 KiB arrived before the watch.
      assert :ok = StreamResponseProcess.consume(pid, :data, <<0, 0, 2, 0, 0>>)
      assert :error = Inbound.watch(pid, Inbound.partial_tracker())

      assert_receive {:DOWN, ^ref, :process, ^pid,
                      {:shutdown, {:misbehaving_peer, :message_too_large}}}
    end

    test "more than a few headers, trailers or errors (interim responses) stop it" do
      {pid, ref} = response_process()
      assert :ok = Inbound.watch(pid, Inbound.partial_tracker())

      interim =
        GRPC.RPCError.exception(GRPC.Status.internal(), "status got is 103 instead of 200")

      assert :ok = StreamResponseProcess.consume(pid, :headers, [{":status", "200"}])

      for _ <- 1..7, do: assert(:ok = StreamResponseProcess.consume(pid, :error, interim))

      assert {:error, {:shutdown, {:misbehaving_peer, :too_many_headers}}} =
               StreamResponseProcess.consume(pid, :error, interim)

      assert_receive {:DOWN, ^ref, :process, ^pid,
                      {:shutdown, {:misbehaving_peer, :too_many_headers}}}
    end

    test "it records since when a message has been incomplete, and forgets once it is whole" do
      {pid, _ref} = response_process()
      partial = Inbound.partial_tracker()
      assert :ok = Inbound.watch(pid, partial)
      assert Inbound.partial_since(partial) == nil

      whole = frame(heartbeat())
      before = System.monotonic_time(:millisecond)
      assert :ok = StreamResponseProcess.consume(pid, :data, binary_part(whole, 0, 3))
      since = Inbound.partial_since(partial)
      assert is_integer(since) and since >= before

      assert :ok =
               StreamResponseProcess.consume(
                 pid,
                 :data,
                 binary_part(whole, 3, byte_size(whole) - 3)
               )

      assert Inbound.partial_since(partial) == nil

      # A frame that ends one message and begins the next: the next one's time.
      assert :ok = StreamResponseProcess.consume(pid, :data, whole <> <<0>>)
      assert Inbound.partial_since(partial) >= since
    end

    test "bytes that aren't protobuf stop it" do
      {pid, _ref} = response_process()

      assert {:error, {:shutdown, {:misbehaving_peer, "invalid protobuf"}}} =
               StreamResponseProcess.consume(pid, :data, frame(<<0x0A, 5>>))
    end
  end

  describe "against a healer" do
    setup do
      :persistent_term.put({FakeHealer, :test}, self())

      start_supervised!(
        {GRPC.Server.Supervisor,
         servers: [FakeHealer],
         port: @port,
         start_server: true,
         adapter_opts: [ip: {127, 0, 0, 1}]}
      )

      start_supervised!(
        {Link, patient: "p", healer: "127.0.0.1:#{@port}", insecure_loopback: true}
      )

      assert_receive {:hello, healer, hello}, 5_000
      welcome = %V1.Welcome{session_id: Base.encode16(hello.probe_nonce, case: :lower) <> ".x"}
      %{healer: healer, welcome: welcome}
    end

    test "a Welcome repeated in one message is never decoded: the link reconnects", %{
      healer: healer,
      welcome: welcome
    } do
      once = V1.HealerMessage.encode(%V1.HealerMessage{body: {:welcome, welcome}})
      send(healer, {:send, [{:raw, once <> once}]})

      # The link dials again; it never became ready on that Welcome.
      assert_receive {:hello, _healer, _hello}, 5_000
      refute Link.status().status == :ready
    end

    test "a disconnect ends the stream's response process and its buffered data", %{
      healer: healer,
      welcome: welcome
    } do
      %{stream: %{payload: %{stream_response_pid: old}}} = :sys.get_state(Link)
      ref = Process.monitor(old)

      # A Welcome for another session: the link drops the connection.
      foreign = %{welcome | session_id: Base.encode16(<<9::128>>, case: :lower) <> ".x"}
      send(healer, {:send, [%V1.HealerMessage{body: {:welcome, foreign}}]})

      assert_receive {:DOWN, ^ref, :process, ^old, _}, 5_000
      assert_receive {:hello, _healer, _hello}, 5_000
    end

    test "close/1 ends a channel's connection and any stream response process left over" do
      {:ok, channel} =
        GRPC.Stub.connect("127.0.0.1:#{@port}", adapter: GRPC.Client.Adapters.Mint)

      conn = channel.adapter_payload.conn_pid
      stream = V1.ProbeLink.Stub.connect(channel, codec: Inbound)
      stream = GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: {:hello, %V1.Hello{}}})
      response = stream.payload.stream_response_pid
      refs = Enum.map([conn, response], &Process.monitor/1)

      assert :ok = Link.close(channel)
      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)
      refute Process.info(self(), :links) |> elem(1) |> Enum.member?(response)
    end

    test "a healer that floods a stalled link is cut off", %{healer: healer, welcome: welcome} do
      test = self()
      handler = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler,
        [:grpc, :client, :mint, :stream_response, :dead],
        fn _event, _measures, meta, _ -> send(test, {:dead, meta.reason}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      send(healer, {:send, [%V1.HealerMessage{body: {:welcome, welcome}}]})
      wait_until(fn -> Link.status().status == :ready end)

      # The link takes nothing while suspended; the healer sends on.
      :sys.suspend(Link)
      beat = %V1.HealerMessage{body: {:heartbeat, %V1.Heartbeat{}}}
      send(healer, {:send, List.duplicate(beat, 200)})

      assert_receive {:dead, {:shutdown, {:misbehaving_peer, :inbound_backlog}}}, 5_000
      :sys.resume(Link)

      # And it reconnects.
      assert_receive {:hello, _healer, _hello}, 5_000
    end
  end

  describe "a message that stays incomplete" do
    setup do
      :persistent_term.put({FakeHealer, :test}, self())

      start_supervised!(
        {GRPC.Server.Supervisor,
         servers: [FakeHealer],
         port: @port,
         start_server: true,
         adapter_opts: [ip: {127, 0, 0, 1}]}
      )

      start_supervised!(
        {Link, patient: "p", healer: "127.0.0.1:#{@port}", insecure_loopback: true}
      )

      assert_receive {:hello, _healer, _hello}, 5_000
      :ok
    end

    test "closes the stream after 5 s: the link reconnects" do
      %{inbound_partial: partial} = :sys.get_state(Link)
      assert partial != nil

      # As the watch records it: a message begun 6 s ago and still incomplete.
      :atomics.put(partial, 2, System.monotonic_time(:millisecond) - 6_000)
      :atomics.put(partial, 1, 1)

      assert_receive {:hello, _healer, _hello}, 5_000
      refute :sys.get_state(Link).inbound_partial == partial
    end

    test "a message incomplete for less than that is left alone" do
      %{inbound_partial: partial} = :sys.get_state(Link)
      :atomics.put(partial, 2, System.monotonic_time(:millisecond) - 1_000)
      :atomics.put(partial, 1, 1)

      refute_receive {:hello, _healer, _hello}, 1_500
      assert :sys.get_state(Link).inbound_partial == partial
    end
  end

  defp wait_until(f, tries \\ 100) do
    cond do
      f.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && wait_until(f, tries - 1)
    end
  end
end
