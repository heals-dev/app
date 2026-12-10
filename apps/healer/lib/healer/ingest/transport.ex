defmodule Healer.Ingest.Transport do
  @moduledoc """
  How the HTTP ingest endpoint listens.

  With `tls: [certfile: ..., keyfile: ...]` it serves HTTPS with the heals TLS
  profile (`HealProtocol.TLS`: TLS 1.3 only, AES-256-GCM, hybrid post-quantum
  key exchange first). Senders authenticate with the bearer token.

  Without TLS it may only bind to loopback, like the probe link: a token sent
  in plaintext over a network would be worthless.
  """

  alias Healer.ProbeLink.TLS

  @doc "Bandit options for this config, or why the healer refuses to start."
  @spec bandit_opts(keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def bandit_opts(cfg) do
    ip = Keyword.fetch!(cfg, :ip)
    base = [plug: Healer.Ingest.Router, ip: ip, port: Keyword.fetch!(cfg, :port)]

    case cfg[:tls] do
      nil ->
        if TLS.loopback?(ip),
          do: {:ok, base},
          else:
            {:error,
             "HTTP ingest without TLS may only bind to loopback, not #{:inet.ntoa(ip)}: configure tls"}

      tls when is_list(tls) ->
        {:ok,
         base ++
           [
             scheme: :https,
             certfile: Keyword.fetch!(tls, :certfile),
             keyfile: Keyword.fetch!(tls, :keyfile),
             thousand_island_options: [transport_options: HealProtocol.TLS.ssl_opts()]
           ]}
    end
  end
end
