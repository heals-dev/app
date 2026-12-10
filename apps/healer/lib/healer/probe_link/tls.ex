defmodule Healer.ProbeLink.TLS do
  @moduledoc """
  Transport settings for the ProbeLink endpoint.

  With `tls: [certfile: ..., keyfile: ..., cacertfile: ...]` the endpoint
  requires mutual TLS: every probe must present a certificate signed by the
  CA, and its identity comes from that certificate (`Healer.ProbeLink.Identity`).
  The protocol profile is `HealProtocol.TLS`: TLS 1.3 only, AES-256-GCM,
  hybrid post-quantum key exchange (P-384 + ML-KEM-1024) first.

  Without TLS the endpoint may only bind to a loopback address. Anything else
  refuses to start, so an unauthenticated port is never exposed by accident.
  """

  @doc "Adapter options for `GRPC.Server.Supervisor`, or an error explaining the refusal."
  @spec adapter_opts(keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def adapter_opts(cfg) do
    ip = Keyword.fetch!(cfg, :ip)

    case cfg[:tls] do
      nil ->
        if loopback?(ip),
          do: {:ok, [ip: ip]},
          else:
            {:error,
             "ProbeLink without TLS may only bind to loopback, not #{:inet.ntoa(ip)}: configure tls"}

      tls when is_list(tls) ->
        ssl =
          [
            certfile: Keyword.fetch!(tls, :certfile),
            keyfile: Keyword.fetch!(tls, :keyfile),
            cacertfile: Keyword.fetch!(tls, :cacertfile),
            verify: :verify_peer,
            fail_if_no_peer_cert: true
          ] ++ HealProtocol.TLS.ssl_opts()

        {:ok, [ip: ip, cred: GRPC.Credential.new(ssl: ssl)]}
    end
  end

  @doc false
  def loopback?({127, _, _, _}), do: true
  def loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def loopback?(_), do: false
end
