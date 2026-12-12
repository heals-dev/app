defmodule Healer.ProbeLink.Framing do
  @moduledoc """
  A Cowboy stream handler in front of the adapter's (`:grpc_stream_h`,
  `Healer.Application.probe_link_server/2`) that follows each request's gRPC
  framing as its bytes arrive, in the connection process.

  A stream whose data ends inside a message (its 5-byte length prefix read,
  not all of its bytes) is counted among its peer's streams inside a
  message (`Healer.PendingProbeRegistry`, key `{:incomplete, peer}`) from
  then until the message's last byte arrives or the stream ends. Until then
  the message's bytes are buffered for the stream, charged to no other
  budget. A stream that would make its peer's count more than
  `max_incomplete_per_peer` (config `:probe_link`, default 16) is refused
  there and then: `RESOURCE_EXHAUSTED` (`too_many_incomplete`), and the
  stream ends. So at no moment does a peer hold more than that many
  incomplete messages, however it times them. A peer is its certificate's
  identity under TLS, else its address (`Healer.ProbeLink.Server`).

  A message whose prefix and last byte arrive in the same chunk is never
  counted. How long a message may take to arrive is bounded separately
  (`message_timeout_ms`, `Healer.ProbeLink.Server`).
  """
  @behaviour :cowboy_stream

  alias Healer.ProbeLink.Server

  @registry Healer.PendingProbeRegistry

  @impl true
  def init(stream_id, req, opts) do
    {commands, next} = :cowboy_stream.init(stream_id, req, opts)

    state = %{
      next: next,
      cert: cert(req),
      address: :cowboy_req.peer(req),
      peer: nil,
      prefix: <<>>,
      remaining: 0,
      counted?: false,
      refused?: false,
      sent: sent(:none, commands)
    }

    {commands, state}
  end

  @impl true
  def data(_stream_id, _fin, _data, %{refused?: true} = s), do: {[], s}

  def data(stream_id, fin, data, s) do
    s = scan(s, data)

    case count(stream_id, s) do
      {:ok, s} ->
        {commands, next} = :cowboy_stream.data(stream_id, fin, data, s.next)
        {commands, %{s | next: next, sent: sent(s.sent, commands)}}

      {:refuse, s} ->
        refuse(s)
    end
  end

  @impl true
  def info(stream_id, info, s) do
    {commands, next} = :cowboy_stream.info(stream_id, info, s.next)
    {commands, %{s | next: next, sent: sent(s.sent, commands)}}
  end

  @impl true
  def terminate(stream_id, reason, s) do
    uncount(stream_id, s)
    :cowboy_stream.terminate(stream_id, reason, s.next)
  end

  @impl true
  def early_error(stream_id, reason, partial_req, resp, opts),
    do: :cowboy_stream.early_error(stream_id, reason, partial_req, resp, opts)

  # Walks the chunk's gRPC framing: what is left of the current message,
  # and a length prefix split across chunks.
  defp scan(s, <<>>), do: s

  defp scan(%{remaining: left} = s, data) when left > 0 do
    skip = min(left, byte_size(data))
    scan(%{s | remaining: left - skip}, binary_part(data, skip, byte_size(data) - skip))
  end

  defp scan(%{prefix: prefix} = s, data) do
    take = min(5 - byte_size(prefix), byte_size(data))
    rest = binary_part(data, take, byte_size(data) - take)

    case prefix <> binary_part(data, 0, take) do
      <<_flag::8, length::32>> -> scan(%{s | prefix: <<>>, remaining: length}, rest)
      partial -> %{s | prefix: partial}
    end
  end

  # Inside a message: counted (register first, then count, and take it back
  # if over, so concurrent streams can't all see room). Out of it: uncounted.
  defp count(stream_id, %{remaining: left, counted?: false} = s) when left > 0 do
    s = with_peer(s)
    key = {:incomplete, s.peer}
    {:ok, _} = Registry.register(@registry, key, stream_id)

    if Registry.count_match(@registry, key, :_) > Server.max_incomplete() do
      Registry.unregister_match(@registry, key, stream_id)
      {:refuse, s}
    else
      {:ok, %{s | counted?: true}}
    end
  end

  defp count(stream_id, %{remaining: 0, counted?: true} = s) do
    uncount(stream_id, s)
    {:ok, %{s | counted?: false}}
  end

  defp count(_stream_id, s), do: {:ok, s}

  defp uncount(stream_id, %{counted?: true, peer: peer}),
    do: Registry.unregister_match(@registry, {:incomplete, peer}, stream_id)

  defp uncount(_stream_id, _s), do: :ok

  defp with_peer(%{peer: nil} = s), do: %{s | peer: Server.peer_of(s.cert, s.address)}
  defp with_peer(s), do: s

  # A gRPC status in the form the response so far allows: trailers-only
  # before any headers, trailers after them; then the stream ends.
  defp refuse(s) do
    why = "the peer has more than #{Server.max_incomplete()} messages arriving at once"
    Server.closed(s.cert, s.address, why)

    status = %{
      "grpc-status" => "8",
      "grpc-message" => "too_many_incomplete: " <> why
    }

    commands =
      case s.sent do
        :none -> [{:response, 200, Map.put(status, "content-type", "application/grpc"), ""}]
        :headers -> [{:trailers, status}]
        :done -> []
      end

    {commands ++ [:stop], %{s | refused?: true}}
  end

  # How much of the response the next handler has sent.
  defp sent(sent, commands) do
    Enum.reduce(commands, sent, fn
      {:headers, _, _}, :none -> :headers
      {:response, _, _, _}, _ -> :done
      {:trailers, _}, _ -> :done
      {:data, :fin, _}, _ -> :done
      _, sent -> sent
    end)
  end

  defp cert(req) do
    case :cowboy_req.cert(req) do
      der when is_binary(der) -> der
      _ -> nil
    end
  end
end
