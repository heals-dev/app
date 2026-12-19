defmodule Healer.ProbeLinkTest do
  @moduledoc "End to end over real gRPC: a client stream into the healer's endpoint."
  use Healer.DataCase, async: false

  alias Healer.Application, as: App
  alias Healer.Ingest.Throttle
  alias Healer.ProbeLink.Server
  alias HealProtocol.Convert
  alias Heals.V1

  @moduletag :capture_log
  # HEALS_TEST_PROBE_LINK_PORT moves the test listener off a port something else holds.
  @port String.to_integer(System.get_env("HEALS_TEST_PROBE_LINK_PORT", "17443"))

  setup do
    # The endpoint as the healer starts it.
    start_supervised!(Healer.Application.probe_link_server(@port, ip: {127, 0, 0, 1}))

    {:ok, channel} = GRPC.Stub.connect("127.0.0.1:#{@port}", adapter: GRPC.Client.Adapters.Mint)
    on_exit(fn -> GRPC.Stub.disconnect(channel) end)
    %{channel: channel}
  end

  defp exchange(channel, messages) do
    stream = V1.ProbeLink.Stub.connect(channel)
    {last, rest} = List.pop_at(messages, -1)
    stream = Enum.reduce(rest, stream, &GRPC.Stub.send_request(&2, %V1.ProbeMessage{body: &1}))
    stream = GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: last}, end_stream: true)
    {:ok, replies} = GRPC.Stub.recv(stream, timeout: 5_000)
    Enum.map(replies, fn {:ok, %V1.HealerMessage{body: body}} -> body end)
  end

  test "a probe stream carries on past 4 MiB in total (grpc's default body cap)", %{
    channel: channel,
    patient: p
  } do
    # Six batches of about 1 MiB each: every message is under the 1.25 MiB cap,
    # the stream as a whole is well past 4 MiB.
    pad = String.duplicate("x", 1_000_000)

    batches =
      for i <- 1..6 do
        s = signal(p, %{subject: "big-#{i}", data: %{"pad" => pad}})
        {:signals, %V1.SignalBatch{signals: [Convert.signal_to_wire(s)], batch_id: i}}
      end

    replies =
      exchange(
        channel,
        [
          {:hello,
           %V1.Hello{
             probe_nonce: :crypto.strong_rand_bytes(16),
             patient: p,
             probe_kind: "beam",
             protocol_version: HealProtocol.version()
           }}
        ] ++ batches ++ [{:heartbeat, %V1.Heartbeat{}}]
      )

    assert [{:welcome, _} | rest] = replies
    assert length(Enum.filter(rest, &match?({:batch_ack, _}, &1))) == 6
    assert {:heartbeat, _} = List.last(rest)
  end

  test "a probe says hello, sends signals, and an incident appears", %{
    channel: channel,
    patient: p
  } do
    signals = [signal(p), signal(p), signal(p, %{kind: :supervisor_gave_up, severity: :critical})]

    replies =
      exchange(channel, [
        {:hello,
         %V1.Hello{
           probe_nonce: :crypto.strong_rand_bytes(16),
           patient: p,
           probe_kind: "beam",
           protocol_version: HealProtocol.version()
         }},
        {:signals, %V1.SignalBatch{signals: Enum.map(signals, &Convert.signal_to_wire/1)}},
        {:heartbeat, %V1.Heartbeat{}}
      ])

    assert [{:welcome, %V1.Welcome{session_id: id}}, {:heartbeat, _}] = replies
    # The hex of the probe's nonce, ".", and 16 random bytes in hex.
    assert [nonce_hex, rand_hex] = String.split(id, ".")
    assert byte_size(nonce_hex) == 32 and byte_size(rand_hex) == 32

    eventually(fn -> length(Healer.Incidents.for_patient(p)) == 2 end)
    by_kind = Healer.Incidents.for_patient(p) |> Map.new(&{&1.kind, &1})
    assert %{signal_count: 2, severity: "error"} = by_kind["crash"]
    assert %{signal_count: 1, severity: "critical"} = by_kind["supervisor_gave_up"]
  end

  defp with_probe_link(changes) do
    cfg = Application.fetch_env!(:healer, :probe_link)
    Application.put_env(:healer, :probe_link, Keyword.merge(cfg, changes))
    on_exit(fn -> Application.put_env(:healer, :probe_link, cfg) end)
  end

  defp hello(p),
    do:
      {:hello,
       %V1.Hello{
         probe_nonce: :crypto.strong_rand_bytes(16),
         patient: p,
         probe_kind: "beam",
         protocol_version: HealProtocol.version()
       }}

  test "a stream that sends no Hello in time is closed", %{channel: channel} do
    with_probe_link(hello_timeout_ms: 200)
    stream = V1.ProbeLink.Stub.connect(channel)
    eventually(fn -> Registry.count(Healer.PendingProbeRegistry) == 1 end)

    assert {:error, %GRPC.RPCError{status: 4, message: "no Hello within the deadline"}} =
             GRPC.Stub.recv(stream, timeout: 3_000)

    eventually(fn -> Registry.count(Healer.PendingProbeRegistry) == 0 end)
  end

  test "a session that goes quiet is closed", %{channel: channel, patient: p} do
    with_probe_link(idle_timeout_ms: 300)
    stream = V1.ProbeLink.Stub.connect(channel)
    stream = GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: hello(p)})
    {:ok, replies} = GRPC.Stub.recv(stream, timeout: 3_000)
    assert {:ok, %V1.HealerMessage{body: {:welcome, _}}} = Enum.at(replies, 0)
    assert Registry.count(Healer.PendingProbeRegistry) == 0
    assert Registry.lookup(Healer.SessionRegistry, p) != []

    # A heartbeat keeps it open past the idle timeout...
    Process.sleep(200)
    GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: {:heartbeat, %V1.Heartbeat{}}})
    Process.sleep(200)
    assert Registry.lookup(Healer.SessionRegistry, p) != []
    # ...and silence closes it.
    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) == [] end)
  end

  test "a peer has a bounded number of streams waiting for their Hello", %{
    channel: channel,
    patient: p
  } do
    with_probe_link(max_pending_per_peer: 2)
    # A stream that said Hello no longer counts.
    session = V1.ProbeLink.Stub.connect(channel)
    session = GRPC.Stub.send_request(session, %V1.ProbeMessage{body: hello(p)})
    {:ok, replies} = GRPC.Stub.recv(session, timeout: 3_000)
    assert {:ok, %V1.HealerMessage{body: {:welcome, _}}} = Enum.at(replies, 0)

    _waiting = for _ <- 1..2, do: V1.ProbeLink.Stub.connect(channel)
    eventually(fn -> Registry.count(Healer.PendingProbeRegistry) == 2 end)

    over = V1.ProbeLink.Stub.connect(channel)
    {:ok, replies} = GRPC.Stub.recv(over, timeout: 3_000)

    assert [{:ok, %V1.HealerMessage{body: {:refusal, %V1.Refusal{reason: "too_many_pending"}}}}] =
             Enum.to_list(replies)

    assert Registry.count(Healer.PendingProbeRegistry) == 2
  end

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

  # The decoder would merge the repeats, each one costing as much as all the
  # ones before it: quadratic CPU on the shared healer.
  test "a message that repeats a singular field ends the stream undecoded", %{
    channel: channel,
    patient: p
  } do
    stream = V1.ProbeLink.Stub.connect(channel, codec: RawCodec)
    stream = GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: hello(p)})

    one =
      V1.ProbeMessage.encode(%V1.ProbeMessage{
        body: {:signals, %V1.SignalBatch{signals: [Convert.signal_to_wire(signal(p))]}}
      })

    stream = GRPC.Stub.send_request(stream, {:raw, one <> one <> one}, end_stream: true)
    {:ok, replies} = GRPC.Stub.recv(stream, timeout: 5_000)

    assert [{:ok, %V1.HealerMessage{body: {:welcome, _}}}, {:error, %GRPC.RPCError{} = error}] =
             Enum.to_list(replies)

    assert error.message =~ "repeats a singular field (2)"
    assert Healer.Incidents.for_patient(p) == []
  end

  test "a peer's streams decode within its budget of elements", %{channel: channel, patient: p} do
    with_probe_link(max_decode_elements_per_sender: 50)
    stream = V1.ProbeLink.Stub.connect(channel)
    stream = GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: hello(p)})
    signals = for i <- 1..60, do: Convert.signal_to_wire(signal(p, %{id: "s-#{i}"}))

    stream =
      GRPC.Stub.send_request(
        stream,
        %V1.ProbeMessage{body: {:signals, %V1.SignalBatch{signals: signals, batch_id: 1}}},
        end_stream: true
      )

    {:ok, replies} = GRPC.Stub.recv(stream, timeout: 5_000)

    assert [{:ok, %V1.HealerMessage{body: {:welcome, _}}}, {:error, %GRPC.RPCError{} = error}] =
             Enum.to_list(replies)

    assert error.message =~ "decoding more than 50 elements at once"
    assert Healer.Incidents.for_patient(p) == []
    eventually(fn -> Registry.count(Healer.DecodeRegistry) == 0 end)
  end

  describe "the per-sender decode budget" do
    alias Healer.ProbeLink.Codec

    defp batch(n),
      do:
        V1.ProbeMessage.encode(%V1.ProbeMessage{
          body: {:signals, %V1.SignalBatch{signals: List.duplicate(%V1.Signal{}, n)}}
        })

    # Decodes `bin` in a process of its own bound to `peer`, which holds what
    # it took until told to release it.
    defp holder(peer, bin) do
      test = self()

      pid =
        spawn_link(fn ->
          Codec.bind(peer)

          result =
            try do
              Codec.decode(bin, V1.ProbeMessage)
              :decoded
            rescue
              e in GRPC.RPCError -> {:refused, e.status}
            end

          send(test, {self(), result})

          receive do
            :release -> Codec.release()
          end

          send(test, {self(), :released})
          Process.sleep(:infinity)
        end)

      assert_receive {^pid, result}
      {pid, result}
    end

    test "is shared by the peer's streams, and given back once a message is handled" do
      with_probe_link(max_decode_elements_per_sender: 100)
      peer = {:identity, {:probe, "budget-#{System.unique_integer([:positive])}"}}

      {a, :decoded} = holder(peer, batch(59))
      assert Codec.held(peer) == 60
      # A second stream of the same peer: past the budget, not decoded.
      {_b, {:refused, status}} = holder(peer, batch(59))
      assert status == GRPC.Status.resource_exhausted()
      assert Codec.held(peer) == 60
      # Another peer has its own budget.
      {_c, :decoded} = holder({:address, {127, 0, 0, 9}}, batch(59))

      send(a, :release)
      assert_receive {^a, :released}
      assert Codec.held(peer) == 0
      {_d, :decoded} = holder(peer, batch(59))
    end

    test "doesn't apply where no peer is bound" do
      with_probe_link(max_decode_elements_per_sender: 1)
      assert %V1.ProbeMessage{} = Codec.decode(batch(5), V1.ProbeMessage)
      assert Codec.name() == "proto"
      assert IO.iodata_to_binary(Codec.encode(%V1.ProbeMessage{})) == ""
    end
  end

  test "a peer's stream opens are rate limited", %{channel: channel} do
    with_probe_link(stream_opens_per_second: 1, stream_opens_burst: 2)
    on_exit(&Throttle.reset/0)

    _open = for _ <- 1..2, do: V1.ProbeLink.Stub.connect(channel)
    eventually(fn -> Registry.count(Healer.PendingProbeRegistry) == 2 end)

    over = V1.ProbeLink.Stub.connect(channel)

    assert {:error, %GRPC.RPCError{status: 8, message: "too_many_streams" <> _}} =
             GRPC.Stub.recv(over, timeout: 3_000)
  end

  test "a message past the sender's rate is dropped before it is decoded", %{
    channel: channel,
    patient: p
  } do
    with_probe_link(messages_per_second: 0.001, messages_burst: 1)
    stream = V1.ProbeLink.Stub.connect(channel, codec: RawCodec)
    stream = GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: hello(p)})
    stream = GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: {:heartbeat, %V1.Heartbeat{}}})

    # Over the rate: a message the wire check would refuse is never looked at.
    one =
      V1.ProbeMessage.encode(%V1.ProbeMessage{
        body: {:signals, %V1.SignalBatch{signals: [Convert.signal_to_wire(signal(p))]}}
      })

    stream = GRPC.Stub.send_request(stream, {:raw, one <> one <> one}, end_stream: true)
    {:ok, replies} = GRPC.Stub.recv(stream, timeout: 5_000)

    assert [
             {:ok, %V1.HealerMessage{body: {:welcome, _}}},
             {:ok, %V1.HealerMessage{body: {:heartbeat, _}}}
           ] = Enum.to_list(replies)

    assert Healer.Incidents.for_patient(p) == []
  end

  test "the adapter's error lines for ended streams share the streams' log budget" do
    with_probe_link(log_lines_per_second: 0.001, log_lines_burst: 1)
    on_exit(&Throttle.reset/0)
    Throttle.reset()

    {GRPC.Server.Supervisor, opts} = App.probe_link_server(1, [])
    assert opts[:exception_log_filter] == {Server, :log_exception?}

    rpc = %{reason: GRPC.RPCError.exception(status: :deadline_exceeded, message: "x")}
    assert Server.log_exception?(rpc)
    refute Server.log_exception?(rpc)
    # Anything else is always logged.
    assert Server.log_exception?(%{reason: %RuntimeError{}})
  end

  test "the streams' log budget is per peer, with a cap on all peers behind it" do
    with_probe_link(
      log_lines_per_second: 0.001,
      log_lines_burst: 1,
      stream_log_lines_per_second: 0.001,
      stream_log_lines_burst: 3
    )

    on_exit(&Throttle.reset/0)
    Throttle.reset()

    ended = fn peer, cert ->
      %{
        reason: GRPC.RPCError.exception(status: :deadline_exceeded, message: "x"),
        adapter_extra: [req: %{peer: {peer, 4_000}, cert: cert}]
      }
    end

    flood = ended.({10, 0, 0, 1}, :undefined)
    assert Server.log_exception?(flood)
    for _ <- 1..20, do: refute(Server.log_exception?(flood))

    # One peer past its budget leaves the others theirs; a certificate is a
    # peer of its own, whatever its address.
    assert Server.log_exception?(ended.({10, 0, 0, 2}, :undefined))
    assert Server.log_exception?(ended.({10, 0, 0, 1}, "der"))

    # All peers' budget (3) is used up: another peer's line is dropped too.
    refute Server.log_exception?(ended.({10, 0, 0, 3}, :undefined))
  end

  test "dropped stream log lines are counted, and the next line written says so" do
    with_probe_link(log_lines_per_second: 20, log_lines_burst: 1)
    on_exit(&Throttle.reset/0)
    Throttle.reset()

    ended = %{
      reason: GRPC.RPCError.exception(status: :deadline_exceeded, message: "x"),
      adapter_extra: [req: %{peer: {{10, 0, 0, 9}, 4_000}, cert: :undefined}]
    }

    assert Server.log_exception?(ended)
    refute Server.log_exception?(ended)
    refute Server.log_exception?(ended)
    # A token is back after 50 ms.
    Process.sleep(500)

    log = ExUnit.CaptureLog.capture_log(fn -> assert Server.log_exception?(ended) end)
    assert log =~ "2 earlier lines about this peer's streams dropped"
  end

  test "a connection that sends nothing is closed, with or without streams" do
    with_probe_link(connection_idle_timeout_ms: 300)
    port = @port
    stop_supervised!(GRPC.Server.Supervisor)
    start_supervised!(App.probe_link_server(port, ip: {127, 0, 0, 1}))

    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    # The HTTP/2 preface and an empty SETTINGS frame, then nothing.
    :ok = :gen_tcp.send(sock, ["PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", <<0::24, 4, 0, 0::32>>])
    assert closed?(sock, 3_000)

    # Ranch checks max_connections per connection supervisor, one per
    # acceptor: the configured total is divided among them.
    {GRPC.Server.Supervisor, opts} = App.probe_link_server(port, [])
    a = opts[:adapter_opts]
    assert a[:num_acceptors] * a[:max_connections] <= 16_384
    assert a[:num_acceptors] * a[:max_connections] > 16_000
  end

  test "a probe that doesn't read its replies has its stream ended, not served forever", %{
    patient: p
  } do
    with_probe_link(
      send_timeout_ms: 200,
      max_stream_buffer_bytes: 1,
      max_connection_buffer_bytes: 1
    )

    stop_supervised!(GRPC.Server.Supervisor)
    start_supervised!(App.probe_link_server(@port, ip: {127, 0, 0, 1}))

    # A raw HTTP/2 client that grants a 1-byte window and never opens it more.
    {:ok, conn} =
      Mint.HTTP2.connect(:http, "127.0.0.1", @port, client_settings: [initial_window_size: 1])

    {:ok, conn, ref} =
      Mint.HTTP2.request(
        conn,
        "POST",
        "/heals.v1.ProbeLink/Connect",
        [{"content-type", "application/grpc+proto"}, {"te", "trailers"}],
        :stream
      )

    frame = fn body ->
      bin = V1.ProbeMessage.encode(%V1.ProbeMessage{body: body})
      [<<0, byte_size(bin)::32>>, bin]
    end

    hello =
      {:hello,
       %V1.Hello{
         probe_nonce: :crypto.strong_rand_bytes(16),
         patient: p,
         probe_kind: "beam",
         protocol_version: HealProtocol.version()
       }}

    {:ok, conn} = Mint.HTTP2.stream_request_body(conn, ref, frame.(hello))
    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) != [] end)

    conn =
      Enum.reduce(1..3, conn, fn _, conn ->
        {:ok, conn} =
          Mint.HTTP2.stream_request_body(conn, ref, frame.({:heartbeat, %V1.Heartbeat{}}))

        conn
      end)

    # The replies can't go out: a send gives up, the stream ends, and the
    # session with it.
    assert eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) == [] end, 3_000)
    Mint.HTTP.close(conn)
  end

  test "a stream whose message stays incomplete is closed within twice message_timeout_ms", %{
    patient: p
  } do
    with_probe_link(message_timeout_ms: 300, idle_timeout_ms: 60_000)
    stop_supervised!(GRPC.Server.Supervisor)
    start_supervised!(App.probe_link_server(@port, ip: {127, 0, 0, 1}))

    {:ok, conn} = Mint.HTTP2.connect(:http, "127.0.0.1", @port)

    {:ok, conn, ref} =
      Mint.HTTP2.request(
        conn,
        "POST",
        "/heals.v1.ProbeLink/Connect",
        [{"content-type", "application/grpc+proto"}, {"te", "trailers"}],
        :stream
      )

    bin = V1.ProbeMessage.encode(%V1.ProbeMessage{body: hello(p)})
    {:ok, conn} = Mint.HTTP2.stream_request_body(conn, ref, [<<0, byte_size(bin)::32>>, bin])
    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) != [] end)

    # Waiting between messages is no partial message: the session stays.
    Process.sleep(800)
    assert Registry.lookup(Healer.SessionRegistry, p) != []

    # A message that declares 1 MiB and sends 1 KiB of it, then nothing.
    {:ok, conn} =
      Mint.HTTP2.stream_request_body(conn, ref, [<<0, 1_048_576::32>>, :binary.copy("x", 1024)])

    eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) == [] end, 1_500)
    Mint.HTTP.close(conn)
  end

  test "a peer's stream past max_incomplete_per_peer is refused as its message's prefix arrives",
       %{patient: p} do
    # The incomplete-message deadline is far off: only the count at the
    # prefix can end a stream within this test.
    with_probe_link(
      message_timeout_ms: 60_000,
      max_incomplete_per_peer: 1,
      idle_timeout_ms: 60_000
    )

    stop_supervised!(GRPC.Server.Supervisor)
    start_supervised!(App.probe_link_server(@port, ip: {127, 0, 0, 1}))
    key = {:incomplete, {:address, {127, 0, 0, 1}}}
    incomplete = fn -> Registry.count_match(Healer.PendingProbeRegistry, key, :_) end
    live? = &(Registry.lookup(Healer.SessionRegistry, &1) != [])

    open = fn patient ->
      {:ok, conn} = Mint.HTTP2.connect(:http, "127.0.0.1", @port)

      {:ok, conn, ref} =
        Mint.HTTP2.request(
          conn,
          "POST",
          "/heals.v1.ProbeLink/Connect",
          [{"content-type", "application/grpc+proto"}, {"te", "trailers"}],
          :stream
        )

      bin = V1.ProbeMessage.encode(%V1.ProbeMessage{body: hello(patient)})
      {:ok, conn} = Mint.HTTP2.stream_request_body(conn, ref, [<<0, byte_size(bin)::32>>, bin])
      assert eventually(fn -> live?.(patient) end)
      {conn, ref}
    end

    beat = V1.ProbeMessage.encode(%V1.ProbeMessage{body: {:heartbeat, %V1.Heartbeat{}}})
    frame = <<0, byte_size(beat)::32>> <> beat
    [first, second, third] = [p, p <> "-2", p <> "-3"]

    # The first stream sends a heartbeat's prefix and one byte of it: one
    # incomplete message, counted at once.
    {c1, r1} = open.(first)
    {:ok, c1} = Mint.HTTP2.stream_request_body(c1, r1, binary_part(frame, 0, 6))
    assert eventually(fn -> incomplete.() == 1 end)

    # A second stream's prefix is past the cap: refused there and then.
    {c2, r2} = open.(second)
    started = System.monotonic_time(:millisecond)
    {:ok, c2} = Mint.HTTP2.stream_request_body(c2, r2, [<<0, 1_048_576::32>>, "x"])
    assert eventually(fn -> not live?.(second) end, 5_000)
    assert System.monotonic_time(:millisecond) - started < 10_000
    assert live?.(first) and incomplete.() == 1

    # The first message completes: no longer counted, and another stream's
    # message may begin.
    {:ok, c1} =
      Mint.HTTP2.stream_request_body(c1, r1, binary_part(frame, 6, byte_size(frame) - 6))

    assert eventually(fn -> incomplete.() == 0 end)
    {c3, r3} = open.(third)
    {:ok, c3} = Mint.HTTP2.stream_request_body(c3, r3, [<<0, 1_048_576::32>>, "x"])
    assert eventually(fn -> incomplete.() == 1 end)
    Process.sleep(300)
    assert live?.(first) and live?.(third)

    # A stream that ends inside a message is no longer counted.
    Mint.HTTP.close(c3)
    assert eventually(fn -> incomplete.() == 0 end)
    Enum.each([c1, c2], &Mint.HTTP.close/1)
  end

  defp closed?(sock, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn ->
      :gen_tcp.recv(sock, 0, max(deadline - System.monotonic_time(:millisecond), 1))
    end)
    |> Enum.find(fn
      {:ok, _frames} -> System.monotonic_time(:millisecond) > deadline
      _ -> true
    end)
    |> case do
      {:error, :closed} -> true
      _ -> false
    end
  end

  test "a stream past the stream-open rate is refused and its connection closed" do
    with_probe_link(stream_opens_per_second: 0.001, stream_opens_burst: 1)
    on_exit(&Throttle.reset/0)
    Throttle.reset()
    headers = [{"content-type", "application/grpc"}, {"te", "trailers"}]
    {:ok, conn} = Mint.HTTP2.connect(:http, "127.0.0.1", @port)

    {:ok, conn, _open} =
      Mint.HTTP2.request(conn, "POST", "/heals.v1.ProbeLink/Connect", headers, :stream)

    {:ok, conn, over} =
      Mint.HTTP2.request(conn, "POST", "/heals.v1.ProbeLink/Connect", headers, :stream)

    {conn, response} = until_closed(conn, over, %{}, System.monotonic_time(:millisecond) + 8_000)
    assert {"grpc-status", "8"} in response.headers
    refute Mint.HTTP.open?(conn, :write)
    Mint.HTTP.close(conn)
  end

  # Collects `ref`'s response until the server stops taking new streams on
  # the connection (its GOAWAY) or closes it.
  defp until_closed(conn, ref, acc, deadline) do
    if not Mint.HTTP.open?(conn, :write) or System.monotonic_time(:millisecond) > deadline do
      {conn, acc}
    else
      receive do
        message ->
          case Mint.HTTP2.stream(conn, message) do
            {:ok, conn, responses} ->
              until_closed(conn, ref, gather(responses, ref, acc), deadline)

            {:error, conn, _error, responses} ->
              {conn, gather(responses, ref, acc)}

            :unknown ->
              until_closed(conn, ref, acc, deadline)
          end
      after
        200 -> until_closed(conn, ref, acc, deadline)
      end
    end
  end

  defp gather(responses, ref, acc) do
    Enum.reduce(responses, acc, fn
      {:headers, ^ref, headers}, acc -> Map.update(acc, :headers, headers, &(&1 ++ headers))
      _, acc -> acc
    end)
  end

  # One request on a fresh HTTP/2 connection: its status and headers.
  defp raw_request(method, headers) do
    {:ok, conn} = Mint.HTTP2.connect(:http, "127.0.0.1", @port)

    {:ok, conn, ref} =
      Mint.HTTP2.request(conn, method, "/heals.v1.ProbeLink/Connect", headers, :stream)

    {:ok, conn} = Mint.HTTP2.stream_request_body(conn, ref, :eof)
    response = collect(conn, ref, %{})
    Mint.HTTP.close(conn)
    response
  end

  defp collect(conn, ref, acc) do
    receive do
      message ->
        case Mint.HTTP2.stream(conn, message) do
          # Not this connection's: another client in the test (a gRPC
          # channel going down, say) can put messages in the mailbox.
          :unknown -> collect(conn, ref, acc)
          {:ok, conn, responses} -> collect_responses(conn, ref, acc, responses)
        end
    after
      3_000 -> acc
    end
  end

  defp collect_responses(conn, ref, acc, responses) do
    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, status}, acc -> Map.put(acc, :status, status)
        {:headers, ^ref, headers}, acc -> Map.update(acc, :headers, headers, &(&1 ++ headers))
        _, acc -> acc
      end)

    if Enum.any?(responses, &match?({:done, ^ref}, &1)),
      do: acc,
      else: collect(conn, ref, acc)
  end

  test "requests the adapter can't serve are refused before it, unlogged, and take stream-open tokens",
       %{channel: channel} do
    with_probe_link(stream_opens_per_second: 0.001, stream_opens_burst: 4)
    on_exit(&Throttle.reset/0)
    Throttle.reset()
    grpc = [{"te", "trailers"}]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{status: 415} =
                 raw_request("POST", [{"content-type", "application/grpc+x-evil"} | grpc])

        assert %{status: 415} = raw_request("POST", [{"content-type", "text/evil"} | grpc])

        assert %{status: 200, headers: headers} =
                 raw_request(
                   "POST",
                   [{"content-type", "application/grpc"}, {"grpc-encoding", "x-evil"} | grpc]
                 )

        assert {"grpc-status", "12"} in headers
        assert %{status: 405} = raw_request("GET", [{"content-type", "application/grpc"} | grpc])
      end)

    refute log =~ "evil"
    refute log =~ "codec"

    # Each one took its token: the burst is gone.
    over = V1.ProbeLink.Stub.connect(channel)

    assert {:error, %GRPC.RPCError{status: 8, message: "too_many_streams" <> _}} =
             GRPC.Stub.recv(over, timeout: 3_000)
  end

  test "a grpc-timeout the adapter can't read is refused at the gate, unlogged, with its token",
       %{channel: channel} do
    with_probe_link(stream_opens_per_second: 0.001, stream_opens_burst: 5)
    on_exit(&Throttle.reset/0)
    Throttle.reset()
    grpc = [{"content-type", "application/grpc"}, {"te", "trailers"}]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        for bad <- ["evil", "", "1x", "123456789S", "99999999H"] do
          assert %{status: 200, headers: headers} =
                   raw_request("POST", [{"grpc-timeout", bad} | grpc])

          assert {"grpc-status", "3"} in headers
        end
      end)

    refute log =~ "evil"
    refute log =~ "ArgumentError"
    refute log =~ "FunctionClauseError"

    # Each one took its token: the burst is gone.
    over = V1.ProbeLink.Stub.connect(channel)

    assert {:error, %GRPC.RPCError{status: 8, message: "too_many_streams" <> _}} =
             GRPC.Stub.recv(over, timeout: 3_000)
  end

  test "a well-formed grpc-timeout passes the gate" do
    for ok <- ["5S", "1193H", "99999999n"] do
      assert %{status: 200, headers: headers} =
               raw_request("POST", [
                 {"grpc-timeout", ok},
                 {"content-type", "application/grpc"},
                 {"te", "trailers"}
               ])

      refute {"grpc-status", "3"} in headers
    end
  end

  test "a grpc-web stream is refused: its framing escapes the incomplete-message deadline", %{
    patient: p
  } do
    # At the gate...
    assert %{status: 415} =
             raw_request("POST", [{"content-type", "application/grpc-web"}, {"te", "trailers"}])

    # ...and in connect/2, should anything let one through.
    stop_supervised!(GRPC.Server.Supervisor)

    start_supervised!(
      App.probe_link_server(@port,
        ip: {127, 0, 0, 1},
        middlewares: [GRPC.Server.Adapters.Cowboy.Router, :cowboy_handler]
      )
    )

    {:ok, conn} = Mint.HTTP2.connect(:http, "127.0.0.1", @port)

    {:ok, conn, ref} =
      Mint.HTTP2.request(
        conn,
        "POST",
        "/heals.v1.ProbeLink/Connect",
        [{"content-type", "application/grpc-web"}],
        :stream
      )

    bin = V1.ProbeMessage.encode(%V1.ProbeMessage{body: hello(p)})
    {:ok, conn} = Mint.HTTP2.stream_request_body(conn, ref, [<<0, byte_size(bin)::32>>, bin])
    body = collect_body(conn, ref, "")
    assert body =~ "unsupported_protocol"
    assert Registry.lookup(Healer.SessionRegistry, p) == []
    Mint.HTTP.close(conn)
  end

  defp collect_body(conn, ref, acc) do
    receive do
      message ->
        case Mint.HTTP2.stream(conn, message) do
          # Not this connection's (another client in the test).
          :unknown ->
            collect_body(conn, ref, acc)

          {:ok, conn, responses} ->
            data = for {:data, ^ref, d} <- responses, into: acc, do: d

            if Enum.any?(responses, &match?({:done, ^ref}, &1)) or
                 data =~ "unsupported_protocol",
               do: data,
               else: collect_body(conn, ref, data)
        end
    after
      3_000 -> acc
    end
  end

  test "a stream that doesn't start with Hello is refused", %{channel: channel} do
    assert [{:refusal, %V1.Refusal{reason: "expected_hello"}}] =
             exchange(channel, [{:heartbeat, %V1.Heartbeat{}}])
  end

  test "a real probe's batch is acknowledged only once its signals are stored", %{patient: p} do
    start_supervised!(
      {HealProbe, patient: p, healer: "127.0.0.1:#{@port}", insecure_loopback: true, flush_ms: 20}
    )

    eventually(fn -> HealProbe.Link.status().status == :ready end)
    assert HealProbe.Link.status().acks

    {:ok, s} = HealCore.Signal.new(patient: p, kind: :crash, source: "acked")
    HealProbe.Collector.push(s)

    eventually(fn ->
      HealProbe.Link.status().pending == 0 and Healer.Incidents.for_patient(p) != []
    end)

    assert [%{signal_count: 1}] = Healer.Incidents.for_patient(p)
  end
end
