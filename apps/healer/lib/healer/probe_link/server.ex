defmodule Healer.ProbeLink.Server do
  @moduledoc """
  The gRPC `heals.v1.ProbeLink` endpoint. Each `Connect` stream is one probe
  session, driven by `Healer.ProbeLink.Session`.

  A stream costs the healer a process, so streams that can't become a session
  don't stay open:

    * Under TLS, a certificate that may report for no one (`:denied`,
      `:expired` or `:unknown`, `Healer.ProbeLink.Identity`) is refused and
      its stream closed at once, before anything is read. A denied one fails
      the handshake already (`Healer.ProbeLink.Connections`); one that
      expired or was denied since its connection opened has its connections
      closed too, a moment after the refusal.
    * A stream lasts no longer than its certificate: it is closed
      (`unauthenticated`) at the certificate's notAfter, and when a check of
      the certificate, every `recheck_ms` (default 60 s), finds it denied
      (the deny list changed while the stream was open), and so are the
      certificate's connections. The handshake checked expiry only when the
      connection opened.
    * A stream must send its Hello within `hello_timeout_ms` (config
      `:probe_link`, default 10 s), and then some message at least every
      `idle_timeout_ms` (default four heartbeat intervals); otherwise it is
      closed (`deadline_exceeded`).
    * A message that has begun to arrive must be complete within
      `message_timeout_ms` (default 5 s; checked every that long, so it is
      closed within twice that), or the stream is closed
      (`deadline_exceeded`): until it is complete its bytes are buffered for
      the stream and charged to no budget. Probes send at most 1 MiB. So a
      peer may have at most `max_incomplete_per_peer` (default 16) of its
      streams found inside a message at a check at once: a stream found so
      past it is closed at that check (`resource_exhausted`), so a
      certificate's many streams can't hold their incomplete messages
      together for long.
    * A peer may have at most `max_pending_per_peer` streams (default 64)
      waiting for their Hello at a time; a peer is its certificate's identity
      under TLS, else its address. A stream past that is refused at once.
      After a Hello, `max_sessions_per_sender` (`max_sessions_per_patient`
      for a single-patient certificate) applies instead.
    * A peer may open `stream_opens_per_second` streams a second, in bursts
      of up to `stream_opens_burst` (defaults 20 and 1000: a multi-patient
      probe opens one per patient at once). Every request takes its token
      before the adapter's handler runs (`Healer.ProbeLink.Gate`), one that
      is refused for its certificate included (keyed by the certificate
      when it has no identity); one past it is refused there
      (`RESOURCE_EXHAUSTED`, `too_many_streams`), unlogged, and its
      connection is closed. Only plain gRPC over HTTP/2, protobuf, no
      compression gets to `connect/2`; the Gate's refusals write no log
      line.
    * Only plain gRPC framing is served: a stream in any other access mode
      (grpc-web) is refused, and one whose framing the incomplete-message
      check can't follow is closed.
    * A stream's recheck also checks that its certificate still allows the
      session's patient (`multi_patient_probes` may have been narrowed).
    * A connection that sends nothing for `connection_idle_timeout_ms`
      (default 120 s; a live session sends a heartbeat every 15 s) is
      closed, with or without streams, and the endpoint holds at most
      `max_connections` connections (default 16384), one client
      certificate at most `max_connections_per_peer`
      (`Healer.ProbeLink.Connections`).

  After the Hello, each message takes its token from the sender's message
  bucket before it is decoded (`Healer.ProbeLink.Codec`); one past the rate
  is never decoded.

  The healer's lines about streams it refuses or closes, and the adapter's
  error lines for them (`log_exception?/1`), are charged to the log budget
  of the stream's peer (its client certificate, else its address;
  `log_lines_per_second`, `log_lines_burst`), then to one budget of all
  peers' streams (`stream_log_lines_per_second`, default 10, and
  `stream_log_lines_burst`, default 100). So one peer can't use up the
  lines about every other peer's streams. Lines past either are dropped
  and counted, and the next line written says how many were.

  Each message is checked on the wire before it is decoded
  (`HealProtocol.ProtoCodec`): a message that repeats a singular message
  field, which the decoder would merge in quadratic time, or holds more
  elements than a probe message needs, ends the stream without being
  decoded. What a peer's streams may have decoded at once is bounded too
  (`Healer.ProbeLink.Codec`, `max_decode_elements_per_sender`), so many
  streams can't add up to more. It is the only codec: probes speak protobuf,
  and the JSON and grpc-web codecs would decode without the check.
  """
  use GRPC.Server, service: Heals.V1.ProbeLink.Service, codecs: [Healer.ProbeLink.Codec]

  require Logger

  alias Healer.Ingest.Throttle
  alias Healer.ProbeLink.Codec
  alias Healer.ProbeLink.Connections
  alias Healer.ProbeLink.Identity
  alias Healer.ProbeLink.Session
  alias Heals.V1

  @spec connect(Enumerable.t(), GRPC.Server.Stream.t()) :: any()
  def connect(requests, stream) do
    cert = Identity.cert(stream)
    identity = Identity.of_cert(cert, tls?())

    cond do
      # Only plain gRPC framing is tracked for the incomplete-message
      # deadline (`partial/1`); `Healer.ProbeLink.Gate` refuses the rest
      # before it gets here.
      Map.get(stream, :access_mode) != :grpc ->
        refuse(stream, cert, "unsupported_protocol", "this endpoint speaks gRPC only")

      identity == :expired ->
        refuse(stream, cert, "certificate_expired", "this probe's certificate has expired")
        retire(cert)

      identity in [:denied, :unknown] ->
        refuse(
          stream,
          cert,
          "not_authorized",
          "this probe's certificate may report for no patient"
        )

        if identity == :denied, do: retire(cert)

      not pending(identity, stream) ->
        refuse(
          stream,
          cert,
          "too_many_pending",
          "this probe already has #{cfg(:max_pending_per_peer, 64)} streams waiting for Hello"
        )

      true ->
        run(requests, stream, identity, cert)
    end
  end

  defp run(requests, stream, identity, cert) do
    peer = peer(identity, address(stream))

    watchdog =
      watch(self(), cfg(:hello_timeout_ms, 10_000), idle_timeout_ms(), cert, stream, peer)

    Codec.bind(peer)

    final =
      Enum.reduce_while(requests, Session.new(stream, identity), fn message, session ->
        send(watchdog, :got)
        {verdict, replies, next} = Session.handle(message, session)
        Codec.release()
        send(watchdog, :seen)
        if session.state == :awaiting_hello and next.state == :ready, do: ready(watchdog, next)
        Enum.each(replies, &GRPC.Server.send_reply(stream, &1))
        {verdict, next}
      end)

    Session.close(final)
  end

  # The Hello was accepted: the stream no longer counts as pending, and from
  # now on only the idle timeout applies.
  defp ready(watchdog, session) do
    Registry.unregister(Healer.PendingProbeRegistry, :pending)
    Codec.pace(session.principal)
    send(watchdog, {:ready, session.patient})
  end

  # Takes a token from the peer's bucket of stream opens, before anything
  # else, refusals included. Under TLS the peer is a certificate's identity,
  # or the certificate itself when it has none (denied, expired or unknown):
  # only an authenticated sender makes those keys. Else an address, in the
  # class of keys anyone can make.
  defp opened?(identity, cert, address) do
    {key, class} =
      case peer(identity, address) do
        {:identity, id} = peer when is_tuple(id) -> {{:probe_streams, peer}, :principal}
        {:identity, _} when is_binary(cert) -> {{:probe_streams, {:cert, hash(cert)}}, :principal}
        peer -> {{:probe_streams, peer}, :open}
      end

    rate = cfg(:stream_opens_per_second, 20)
    burst = cfg(:stream_opens_burst, 1_000)
    Throttle.take(key, 1, rate, burst, class) == 1
  end

  @doc false
  # For `Healer.ProbeLink.Gate`, which takes every request's stream-open
  # token before the adapter's handler runs. `address` is the peer's
  # `{ip, port}` (nil if unknown), `cert` its DER certificate (nil if none).
  @spec take_stream_open(binary() | nil, {:inet.ip_address(), integer()} | nil) :: boolean()
  def take_stream_open(cert, address) do
    opened?(Identity.of_cert(cert, tls?()), cert, address)
  end

  @doc false
  @spec stream_opens() :: number()
  def stream_opens, do: cfg(:stream_opens_per_second, 20)

  @doc false
  # The adapter's exception_log_filter (Healer.Application.probe_link_server):
  # the error line it writes when a stream ends with an RPCError (the codec
  # refusing a message, the watchdog closing a stream) is charged to the log
  # budget of the stream's peer, like the healer's own line for it (`log/2`);
  # anything else is always logged.
  @spec log_exception?(Exception.t()) :: boolean()
  def log_exception?(%{reason: %GRPC.RPCError{}} = exception) do
    case exception |> exception_peer() |> take_log() do
      {:ok, ""} ->
        true

      {:ok, dropped} ->
        Logger.warning("probe stream errors:" <> dropped)
        true

      :drop ->
        false
    end
  end

  def log_exception?(_exception), do: true

  # The peer of the request whose stream ended (the Cowboy adapter's report
  # carries it).
  defp exception_peer(%{adapter_extra: [req: %{} = req]}),
    do: log_peer(Map.get(req, :cert), Map.get(req, :peer))

  defp exception_peer(_exception), do: log_peer(nil, nil)

  # Counts this stream among its peer's streams waiting for a Hello, within
  # the cap. Register first, then count, and take it back if over: concurrent
  # streams can't all see room. The entry goes with the process.
  defp pending(identity, stream) do
    key = {:pending, peer(identity, address(stream))}
    {:ok, _} = Registry.register(Healer.PendingProbeRegistry, :pending, key)

    count =
      Registry.count_select(Healer.PendingProbeRegistry, [
        {{:pending, :_, :"$1"}, [{:==, :"$1", {:const, key}}], [true]}
      ])

    if count > cfg(:max_pending_per_peer, 64) do
      Registry.unregister(Healer.PendingProbeRegistry, :pending)
      false
    else
      true
    end
  end

  defp address(%{adapter: adapter, payload: payload}), do: adapter.get_peer(payload)
  defp address(_stream), do: nil

  defp peer(:none, {ip, _port}), do: {:address, ip}
  defp peer(:none, _address), do: :unknown_address
  defp peer(identity, _address), do: {:identity, identity}

  defp hash(der), do: :crypto.hash(:sha256, der)

  # A certificate that expired or was denied after its connections opened:
  # they are closed (Healer.ProbeLink.Connections.close/1) once this stream's
  # refusal or error has had time to reach the probe.
  @retire_ms 1_000
  defp retire(nil), do: :ok

  defp retire(cert) do
    spawn(fn ->
      Process.sleep(@retire_ms)
      Connections.close(cert)
    end)

    :ok
  end

  defp refuse(stream, cert, reason, detail) do
    log(log_peer(cert, address(stream)), "probe stream refused: #{reason}")

    GRPC.Server.send_reply(stream, %V1.HealerMessage{
      body: {:refusal, %V1.Refusal{reason: reason, detail: detail}}
    })
  end

  # A process that closes the stream when no Hello arrived in time, when no
  # message arrived for idle_ms once the session is ready, when a message
  # stays incomplete (`partial/1`), or when the client certificate (`cert`,
  # nil without TLS) expires or is denied. The stream's process blocks
  # reading the next message, so the watchdog ends it from outside; the
  # session's registry entries go with it.
  defp watch(rpc, hello_ms, idle_ms, cert, stream, peer) do
    spawn(fn ->
      ref = Process.monitor(rpc)

      if cert do
        send(self(), {:expire_at, Identity.not_after(cert)})
        Process.send_after(self(), :recheck, recheck_ms())
      end

      Process.send_after(self(), :partial, message_timeout_ms())
      deadline = System.monotonic_time(:millisecond) + hello_ms

      loop(%{
        rpc: rpc,
        ref: ref,
        ready?: false,
        patient: nil,
        deadline: deadline,
        idle_ms: idle_ms,
        cert: cert,
        handler: handler(stream),
        peer: peer,
        log: log_peer(cert, address(stream)),
        reading?: true,
        partial?: false
      })
    end)
  end

  defp handler(%{payload: %{pid: pid}}) when is_pid(pid), do: pid
  defp handler(_stream), do: nil

  defp loop(w) do
    left = max(w.deadline - System.monotonic_time(:millisecond), 0)

    receive do
      :got -> loop(complete(%{w | reading?: false}))
      :seen when w.ready? -> loop(%{w | deadline: idle_deadline(w), reading?: true})
      :seen -> loop(%{w | reading?: true})
      {:ready, patient} -> loop(%{w | ready?: true, patient: patient, deadline: idle_deadline(w)})
      :partial -> partial(w)
      :recheck -> recheck(w)
      {:expire_at, at} -> if expire_at(at) == :expired, do: expired(w), else: loop(w)
      {:DOWN, ref, :process, _, _} when ref == w.ref -> :ok
    after
      left ->
        if w.ready?,
          do: close(w, "no message within #{w.idle_ms} ms"),
          else: close(w, "no Hello within the deadline")
    end
  end

  defp idle_deadline(w), do: System.monotonic_time(:millisecond) + w.idle_ms

  # Every message_timeout_ms: a message that has begun to arrive (its length
  # prefix read) and was still incomplete at the last check too, while the
  # stream was waiting for it and no message arrived in between, has been
  # arriving for longer than message_timeout_ms. Its bytes are held for the
  # stream until it is complete (the adapter's buffers, not yet charged to
  # any budget), so the stream is closed.
  defp partial(w) do
    Process.send_after(self(), :partial, message_timeout_ms())
    incomplete = if w.reading?, do: incomplete?(w.handler), else: false

    cond do
      incomplete == :untrackable ->
        close(w, "the stream's framing can't be tracked")

      incomplete and w.partial? ->
        close(w, "a message stayed incomplete for #{message_timeout_ms()} ms")

      incomplete and not arriving?(w.peer) ->
        close(
          w,
          "the peer has more than #{cfg(:max_incomplete_per_peer, 16)} messages arriving at once",
          :resource_exhausted
        )

      incomplete ->
        loop(%{w | partial?: true})

      true ->
        loop(complete(w))
    end
  end

  # Counts this stream among its peer's streams inside a message, within
  # max_incomplete_per_peer (as pending/2 counts streams waiting for a
  # Hello). The watchdog holds the entry until the message is complete.
  defp arriving?(peer) do
    key = {:incomplete, peer}
    {:ok, _} = Registry.register(Healer.PendingProbeRegistry, :incomplete, key)

    count =
      Registry.count_select(Healer.PendingProbeRegistry, [
        {{:incomplete, :_, :"$1"}, [{:==, :"$1", {:const, key}}], [true]}
      ])

    if count > cfg(:max_incomplete_per_peer, 16) do
      Registry.unregister(Healer.PendingProbeRegistry, :incomplete)
      false
    else
      true
    end
  end

  defp complete(%{partial?: false} = w), do: w

  defp complete(w) do
    Registry.unregister(Healer.PendingProbeRegistry, :incomplete)
    %{w | partial?: false}
  end

  # Whether the stream's adapter process (GRPC.Server.Adapters.Cowboy.Handler,
  # a cowboy_loop) is inside a message: it tracks the bytes left of the
  # message whose prefix it has read, for plain gRPC framing only. Any other
  # state (another access mode, another adapter or version) can't be
  # tracked, and the deadline can't hold for it: `:untrackable`, and the
  # stream is closed. No answer in time (the process is busy) counts as not
  # inside a message.
  defp incomplete?(nil), do: :untrackable

  defp incomplete?(handler) do
    case :sys.get_state(handler, 1_000) do
      {_req, _env, _module, %{access_mode: :grpc, frame_remaining: left}, _timeout}
      when is_integer(left) ->
        left > 0

      _ ->
        :untrackable
    end
  catch
    :exit, _ -> false
  end

  # The certificate checked again, as a new stream and its Hello would check
  # it: the deny list, or the patients a multi-patient probe may report for,
  # may have changed since the stream opened.
  defp recheck(w) do
    case Identity.from_der(w.cert) do
      id when id in [:denied, :expired, :unknown] ->
        close(w, "the client certificate may no longer report (#{id})", :unauthenticated)
        if id != :unknown, do: retire(w.cert)

      id ->
        if w.patient && not Identity.allows?(id, w.patient) do
          close(
            w,
            "the client certificate may no longer report for the session's patient",
            :unauthenticated
          )
        else
          Process.send_after(self(), :recheck, recheck_ms())
          loop(w)
        end
    end
  end

  defp expired(w) do
    close(w, "the client certificate expired", :unauthenticated)
    retire(w.cert)
  end

  # `:expired` once `at` has passed; until then a timer for it, in steps of
  # at most ~49 days (the longest an Erlang timer runs). No notAfter (an
  # unreadable one): the next recheck decides.
  @max_timer_ms 4_294_967_295
  defp expire_at(at) do
    case at && DateTime.diff(at, DateTime.utc_now(), :millisecond) do
      nil -> :ok
      left when left <= 0 -> :expired
      left -> Process.send_after(self(), {:expire_at, at}, min(left, @max_timer_ms))
    end
  end

  defp close(w, why, status \\ :deadline_exceeded) do
    log(w.log, "probe stream closed: #{why}")
    error = GRPC.RPCError.exception(status: status, message: why)
    Process.exit(w.rpc, {:shutdown, {error, []}})
  end

  # A line about a stream, within its peer's log budget (the same settings
  # as a sender's warnings, Healer.ProbeLink.Session) and then the budget
  # of all peers' streams; past either it is dropped and counted.
  defp log(peer, line) do
    case take_log(peer) do
      {:ok, dropped} -> Logger.warning(line <> dropped)
      :drop -> :ok
    end
  end

  # The peer first, so lines past its own budget never use up the budget
  # of all peers. `{:ok, note}`, the note saying how many lines were
  # dropped since the last one written, or `:drop`.
  defp take_log({key, class}) do
    peer_budget = {cfg(:log_lines_per_second, 1), cfg(:log_lines_burst, 10)}
    all_budget = {cfg(:stream_log_lines_per_second, 10), cfg(:stream_log_lines_burst, 100)}

    with {:ok, mine} <- log_line({:probe_log, {:streams, key}}, peer_budget, class),
         {:ok, all} <- log_line({:probe_log, :streams}, all_budget, :principal) do
      {:ok, dropped(mine, "this peer's") <> dropped(all, "all peers'")}
    end
  end

  defp log_line(key, {rate, burst}, class), do: Throttle.log_line(key, rate, burst, class)

  defp dropped(0, _whose), do: ""
  defp dropped(n, whose), do: " (#{n} earlier lines about #{whose} streams dropped)"

  # The key of a stream's log budget: its client certificate, which only a
  # peer the TLS handshake accepted has, else its address, in the class of
  # keys anyone can make.
  defp log_peer(cert, _address) when is_binary(cert), do: {{:cert, hash(cert)}, :principal}
  defp log_peer(_cert, {ip, _port}), do: {{:address, ip}, :open}
  defp log_peer(_cert, _address), do: {:unknown_address, :open}

  defp idle_timeout_ms do
    case cfg(:idle_timeout_ms, nil) do
      nil -> 4 * Application.fetch_env!(:healer, :triage)[:heartbeat_seconds] * 1000
      ms -> ms
    end
  end

  defp recheck_ms, do: cfg(:recheck_ms, 60_000)

  defp message_timeout_ms, do: cfg(:message_timeout_ms, 5_000)

  defp cfg(key, default),
    do: Keyword.get(Application.fetch_env!(:healer, :probe_link), key, default)

  defp tls?, do: Application.fetch_env!(:healer, :probe_link)[:tls] != nil
end
