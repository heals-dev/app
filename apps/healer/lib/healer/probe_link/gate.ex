defmodule Healer.ProbeLink.Gate do
  @moduledoc """
  A Cowboy middleware in front of the probe link's gRPC handler (between
  `cowboy_router` and `cowboy_handler`, `Healer.Application.probe_link_server/2`).

  The adapter's handler refuses a request it can't serve (an unregistered
  codec, an unknown `grpc-encoding`, an unknown content-type) on its own,
  before `Healer.ProbeLink.Server.connect/2` runs, and writes an error or
  warning line for each one, with the request's header text in it: any
  probe could fill the log that way, as fast as it sends requests. Such a
  request never reaches the handler: it is refused here, without a log
  line, and still takes its peer's stream-open token
  (`Healer.ProbeLink.Server`), as every stream does.

  What passes: an HTTP/2 POST with content-type `application/grpc` or
  `application/grpc+proto` and no `grpc-encoding` (the server has no
  compressor). Everything else probes don't send: grpc-web (whose framing
  the incomplete-message deadline can't track), JSON, HTTP/1.1, other
  methods. Refusals: 415 for a content-type, 405 for a method, 505 for the
  HTTP version, and a trailers-only gRPC `UNIMPLEMENTED` for an encoding.
  """
  @behaviour :cowboy_middleware

  alias Healer.ProbeLink.Server

  @content_types ["application/grpc", "application/grpc+proto"]

  @impl true
  def execute(req, env) do
    case check(req) do
      :ok ->
        {:ok, req, env}

      {:refuse, status, headers} ->
        _ = Server.take_stream_open(cert(req), :cowboy_req.peer(req))
        {:stop, :cowboy_req.reply(status, headers, req)}
    end
  end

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

      true ->
        :ok
    end
  end

  defp cert(req) do
    case :cowboy_req.cert(req) do
      der when is_binary(der) -> der
      _ -> nil
    end
  end
end
