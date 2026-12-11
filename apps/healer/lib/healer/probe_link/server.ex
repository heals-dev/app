defmodule Healer.ProbeLink.Server do
  @moduledoc """
  The gRPC `heals.v1.ProbeLink` endpoint. Each `Connect` stream is one probe
  session, driven by `Healer.ProbeLink.Session`.

  A stream costs the healer a process, so streams that can't become a session
  don't stay open:

    * Under TLS, a certificate that may report for no one (`:denied` or
      `:unknown`, `Healer.ProbeLink.Identity`) is refused and its stream closed
      at once, before anything is read.
    * A stream must send its Hello within `hello_timeout_ms` (config
      `:probe_link`, default 10 s), and then some message at least every
      `idle_timeout_ms` (default four heartbeat intervals); otherwise it is
      closed (`deadline_exceeded`).
    * A peer may have at most `max_pending_per_peer` streams (default 64)
      waiting for their Hello at a time; a peer is its certificate's identity
      under TLS, else its address. A stream past that is refused at once.
      After a Hello, `max_sessions_per_sender` applies instead.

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
  alias Healer.ProbeLink.Identity
  alias Healer.ProbeLink.Session
  alias Heals.V1

  @spec connect(Enumerable.t(), GRPC.Server.Stream.t()) :: any()
  def connect(requests, stream) do
    identity = Identity.of_stream(stream, tls?())

    cond do
      identity in [:denied, :unknown] ->
        refuse(stream, "not_authorized", "this probe's certificate may report for no patient")

      not pending(identity, stream) ->
        refuse(
          stream,
          "too_many_pending",
          "this probe already has #{cfg(:max_pending_per_peer, 64)} streams waiting for Hello"
        )

      true ->
        run(requests, stream, identity)
    end
  end

  defp run(requests, stream, identity) do
    watchdog = watch(self(), cfg(:hello_timeout_ms, 10_000), idle_timeout_ms())
    Codec.bind(peer(identity, stream))

    final =
      Enum.reduce_while(requests, Session.new(stream, identity), fn message, session ->
        {verdict, replies, next} = Session.handle(message, session)
        Codec.release()
        send(watchdog, :seen)
        if session.state == :awaiting_hello and next.state == :ready, do: ready(watchdog)
        Enum.each(replies, &GRPC.Server.send_reply(stream, &1))
        {verdict, next}
      end)

    Session.close(final)
  end

  # The Hello was accepted: the stream no longer counts as pending, and from
  # now on only the idle timeout applies.
  defp ready(watchdog) do
    Registry.unregister(Healer.PendingProbeRegistry, :pending)
    send(watchdog, :ready)
  end

  # Counts this stream among its peer's streams waiting for a Hello, within
  # the cap. Register first, then count, and take it back if over: concurrent
  # streams can't all see room. The entry goes with the process.
  defp pending(identity, stream) do
    key = {:pending, peer(identity, stream)}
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

  defp peer(:none, %{adapter: adapter, payload: payload}) do
    case adapter.get_peer(payload) do
      {ip, _port} -> {:address, ip}
      _ -> :unknown_address
    end
  end

  defp peer(:none, _stream), do: :unknown_address

  defp peer(identity, _stream), do: {:identity, identity}

  defp refuse(stream, reason, detail) do
    log("probe stream refused: #{reason}")

    GRPC.Server.send_reply(stream, %V1.HealerMessage{
      body: {:refusal, %V1.Refusal{reason: reason, detail: detail}}
    })
  end

  # A process that closes the stream when no Hello arrived in time, or when
  # no message arrived for idle_ms once the session is ready. The stream's
  # process blocks reading the next message, so the watchdog ends it from
  # outside; the session's registry entries go with it.
  defp watch(rpc, hello_ms, idle_ms) do
    spawn(fn ->
      ref = Process.monitor(rpc)
      deadline = System.monotonic_time(:millisecond) + hello_ms
      awaiting_hello(rpc, ref, deadline, idle_ms)
    end)
  end

  defp awaiting_hello(rpc, ref, deadline, idle_ms) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      :seen -> awaiting_hello(rpc, ref, deadline, idle_ms)
      :ready -> idle(rpc, ref, idle_ms)
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      left -> close(rpc, "no Hello within the deadline")
    end
  end

  defp idle(rpc, ref, idle_ms) do
    receive do
      :seen -> idle(rpc, ref, idle_ms)
      :ready -> idle(rpc, ref, idle_ms)
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      idle_ms -> close(rpc, "no message within #{idle_ms} ms")
    end
  end

  defp close(rpc, why) do
    log("probe stream closed: #{why}")
    error = GRPC.RPCError.exception(status: :deadline_exceeded, message: why)
    Process.exit(rpc, {:shutdown, {error, []}})
  end

  # Streams that never become a session share one log budget (the same
  # settings as a sender's warnings, Healer.ProbeLink.Session).
  defp log(line) do
    budget = {cfg(:log_lines_per_second, 1), cfg(:log_lines_burst, 10)}
    if take_log(budget) == 1, do: Logger.warning(line)
  end

  defp take_log({rate, burst}), do: Throttle.take({:probe_log, :streams}, 1, rate, burst)

  defp idle_timeout_ms do
    case cfg(:idle_timeout_ms, nil) do
      nil -> 4 * Application.fetch_env!(:healer, :triage)[:heartbeat_seconds] * 1000
      ms -> ms
    end
  end

  defp cfg(key, default),
    do: Keyword.get(Application.fetch_env!(:healer, :probe_link), key, default)

  defp tls?, do: Application.fetch_env!(:healer, :probe_link)[:tls] != nil
end
