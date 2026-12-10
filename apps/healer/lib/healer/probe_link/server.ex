defmodule Healer.ProbeLink.Server do
  @moduledoc """
  The gRPC `heals.v1.ProbeLink` endpoint. Each `Connect` stream is one probe
  session, driven by `Healer.ProbeLink.Session`.
  """
  use GRPC.Server, service: Heals.V1.ProbeLink.Service

  alias Healer.ProbeLink.Identity
  alias Healer.ProbeLink.Session

  @spec connect(Enumerable.t(), GRPC.Server.Stream.t()) :: any()
  def connect(requests, stream) do
    final =
      Enum.reduce_while(
        requests,
        Session.new(stream, Identity.of_stream(stream, tls?())),
        fn message, session ->
          {verdict, replies, session} = Session.handle(message, session)
          Enum.each(replies, &GRPC.Server.send_reply(stream, &1))
          {verdict, session}
        end
      )

    Session.close(final)
  end

  defp tls?, do: Application.fetch_env!(:healer, :probe_link)[:tls] != nil
end
