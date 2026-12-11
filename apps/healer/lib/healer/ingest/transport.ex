defmodule Healer.Ingest.Transport do
  @moduledoc """
  How the HTTP ingest endpoint listens.

  With `tls: [certfile: ..., keyfile: ...]` it serves HTTPS with the heals TLS
  profile (`HealProtocol.TLS`: TLS 1.3 only, AES-256-GCM, hybrid post-quantum
  key exchange first). Senders authenticate with the bearer token.

  Without TLS it may only bind to loopback, like the probe link: a token sent
  in plaintext over a network would be worthless. Off loopback it also needs
  at least one token (`Healer.Ingest.Access`): TLS alone doesn't say who
  sends. Tokens shorter than 32 bytes are refused. On loopback without a
  token it needs the explicit `insecure_loopback: true`
  (`HEALS_INGEST_INSECURE_LOOPBACK=1`).
  """

  alias Healer.Ingest.Access
  alias Healer.ProbeLink.TLS

  @doc "Bandit options for this config, or why the healer refuses to start."
  @spec bandit_opts(keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def bandit_opts(cfg) do
    ip = Keyword.fetch!(cfg, :ip)

    cond do
      (error = Access.validate(cfg)) != :ok ->
        error

      not TLS.loopback?(ip) and is_nil(cfg[:tls]) ->
        {:error,
         "HTTP ingest without TLS may only bind to loopback, not #{:inet.ntoa(ip)}: configure tls"}

      not TLS.loopback?(ip) and not Access.tokens?(cfg) ->
        {:error,
         "HTTP ingest on #{:inet.ntoa(ip)} needs a token (HEALS_INGEST_TOKEN or http_ingest tokens)"}

      not Access.tokens?(cfg) and not Access.insecure_loopback?(cfg) ->
        {:error,
         "HTTP ingest needs a token (HEALS_INGEST_TOKEN or HEALS_INGEST_TOKENS), " <>
           "or HEALS_INGEST_INSECURE_LOOPBACK=1 for local development on loopback"}

      true ->
        listen(cfg, ip)
    end
  end

  defp listen(cfg, ip) do
    base = [plug: Healer.Ingest.Router, ip: ip, port: Keyword.fetch!(cfg, :port)]

    case cfg[:tls] do
      nil ->
        {:ok, base}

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
