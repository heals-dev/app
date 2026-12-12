defmodule Healer.ProbeLink.Gate do
  @moduledoc """
  A Cowboy middleware in front of the probe link's gRPC handler (between
  `cowboy_router` and `cowboy_handler`, `Healer.Application.probe_link_server/2`).

  Every request first takes a token from its peer's bucket of stream opens
  (`take_stream_open/2`, `Healer.ProbeLink.Server`), one refused here
  included: a request past it is refused with a trailers-only gRPC
  `RESOURCE_EXHAUSTED` (`too_many_streams`), and its connection is closed
  (a GOAWAY, then the connection ends once its streams are done), so a
  flood of streams costs one call each and a reconnect, a new handshake,
  per burst. Probes open one stream per connection.

  The adapter's handler refuses a request it can't serve (an unregistered
  codec, an unknown `grpc-encoding`, an unknown content-type) on its own,
  before `Healer.ProbeLink.Server.connect/2` runs, and writes an error or
  warning line for each one, with the request's header text in it: any
  probe could fill the log that way, as fast as it sends requests. Such a
  request never reaches the handler: it is refused here, without a log
  line. The handler also parses `grpc-timeout` before the RPC process
  exists, and a malformed one (or one past the longest timer, about 49
  days) crashes it, with a stack trace in the log: one is refused here
  too. No other request header is parsed before `connect/2`.

  What passes: an HTTP/2 POST with content-type `application/grpc` or
  `application/grpc+proto`, no `grpc-encoding` (the server has no
  compressor), and no `grpc-timeout` or one of 1 to 8 digits and a unit
  (`H`, `M`, `S`, `m`, `u`, `n`) of at most about 49 days. Everything else
  probes don't send: grpc-web (whose framing the incomplete-message
  deadline can't track), JSON, HTTP/1.1, other methods. Refusals: 415 for
  a content-type, 405 for a method, 505 for the HTTP version, a
  trailers-only gRPC `UNIMPLEMENTED` for an encoding and `INVALID_ARGUMENT`
  for a timeout.
  """
  @behaviour :cowboy_middleware

  alias Healer.ProbeLink.Server

  @content_types ["application/grpc", "application/grpc+proto"]
  # The adapter arms a timer for the deadline: past this it raises.
  @max_timer_ms 4_294_967_295
  @unit_ms %{"H" => 3_600_000, "M" => 60_000, "S" => 1_000, "m" => 1}

  @impl true
  def execute(req, env) do
    opened? = Server.take_stream_open(cert(req), :cowboy_req.peer(req))

    case {opened?, check(req)} do
      {true, :ok} ->
        {:ok, req, env}

      {true, {:refuse, status, headers}} ->
        {:stop, :cowboy_req.reply(status, headers, req)}

      {false, _} ->
        {:refuse, status, headers} =
          trailers_only(
            "8",
            "too_many_streams: this probe may open #{Server.stream_opens()} streams a second"
          )

        req = :cowboy_req.reply(status, headers, req)
        close(req)
        {:stop, req}
    end
  end

  # Closes the request's connection gracefully, as `sys:terminate/2` does
  # (Cowboy's own way to): a GOAWAY, no new streams after a moment, and the
  # end once its streams are done. Sent as a message from this process, so
  # it reaches the connection after the reply. No answer comes.
  defp close(%{pid: conn}) when is_pid(conn) do
    send(conn, {:system, {self(), make_ref()}, {:terminate, {:shutdown, :too_many_streams}}})
    :ok
  end

  defp close(_req), do: :ok

  defp check(req) do
    cond do
      :cowboy_req.version(req) != :"HTTP/2" ->
        {:refuse, 505, %{}}

      :cowboy_req.method(req) != "POST" ->
        {:refuse, 405, %{"allow" => "POST"}}

      :cowboy_req.header("content-type", req) not in @content_types ->
        {:refuse, 415, %{"accept" => "application/grpc"}}

      :cowboy_req.header("grpc-encoding", req) != :undefined ->
        {:refuse, 200,
         %{
           "content-type" => "application/grpc",
           "grpc-status" => "12",
           "grpc-message" => "unsupported grpc-encoding",
           "grpc-accept-encoding" => "identity"
         }}

      not timeout?(:cowboy_req.header("grpc-timeout", req)) ->
        trailers_only("3", "malformed grpc-timeout")

      true ->
        :ok
    end
  end

  defp trailers_only(status, message) do
    {:refuse, 200,
     %{"content-type" => "application/grpc", "grpc-status" => status, "grpc-message" => message}}
  end

  # What `GRPC.Transport.Utils.decode_timeout/1` reads without raising, and
  # what the timer the handler arms for it can hold (u and n round down).
  defp timeout?(:undefined), do: true

  defp timeout?(value) do
    case Regex.run(~r/\A([0-9]{1,8})([HMSmun])\z/, value) do
      [_, digits, unit] -> String.to_integer(digits) * Map.get(@unit_ms, unit, 0) <= @max_timer_ms
      nil -> false
    end
  end

  defp cert(req) do
    case :cowboy_req.cert(req) do
      der when is_binary(der) -> der
      _ -> nil
    end
  end
end
