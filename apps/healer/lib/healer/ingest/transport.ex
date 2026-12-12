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

  alias Healer.HTTP.{Forwarded, Listener}
  alias Healer.Ingest.Access
  alias Healer.ProbeLink.TLS

  @doc "Bandit options for this config, or why the healer refuses to start."
  @spec bandit_opts(keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def bandit_opts(cfg) do
    with :ok <- Access.validate(cfg),
         :ok <- Forwarded.validate(cfg),
         do: check(cfg, Keyword.fetch!(cfg, :ip))
  end

  defp check(cfg, ip) do
    cond do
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
    base =
      [plug: Healer.Ingest.Router, ip: ip, port: Keyword.fetch!(cfg, :port)] ++ http_options(cfg)

    case cfg[:tls] do
      nil ->
        {:ok, base ++ [thousand_island_options: limits(cfg, :http_ingest)]}

      tls when is_list(tls) ->
        {:ok,
         base ++
           [
             scheme: :https,
             certfile: Keyword.fetch!(tls, :certfile),
             keyfile: Keyword.fetch!(tls, :keyfile),
             thousand_island_options: limits(cfg, :http_ingest, HealProtocol.TLS.ssl_opts())
           ]}
    end
  end

  @acceptors 10
  @totals %{http_ingest: 4_096, approvals_api: 1_024}

  @doc """
  Thousand Island options that bound `listener` (`:http_ingest` or
  `:approvals_api`): at most `max_connections` (default #{4_096} and
  #{1_024}, 32 times one address's share, so a handful of addresses can't
  take it all) in all, `read_timeout_ms` (default 15 s) of silence on a
  connection, and, through its transport (`Healer.HTTP.Listener`, TLS with
  `tls_opts`), `max_connections_per_address` connections from one address
  and `request_timeout_ms` for a request to arrive. Thousand Island's own
  defaults (100 acceptors of 16,384 connections each) are no bound at all:
  they let unauthenticated clients use up the sockets the whole healer
  shares. Its limit is per acceptor, so the total is divided among them.
  Under TLS, OTP's own line for each failed handshake (`notice`, before
  any authentication) is off: `log_level: :error`.
  """
  @spec limits(keyword(), atom(), keyword() | nil) :: keyword()
  def limits(cfg, listener, tls_opts \\ nil) do
    total = cfg[:max_connections] || @totals[listener]
    acceptors = min(@acceptors, total)

    [
      num_acceptors: acceptors,
      num_connections: max(div(total, acceptors), 1),
      read_timeout: cfg[:read_timeout_ms] || 15_000,
      transport_module: if(tls_opts, do: Listener.SSL, else: Listener.TCP),
      transport_options:
        Listener.options(listener) ++ if(tls_opts, do: [log_level: :error] ++ tls_opts, else: [])
    ]
  end

  @doc """
  Bandit's HTTP options for a listener: HTTP/1.1 only, with at most
  `max_requests_per_connection` (default #{100}) requests on one
  connection, so keep-alive can't hold a connection forever. HTTP/2 is off:
  its streams run apart from the connection, outside the per-request
  deadline (`Healer.HTTP.Watchdog`).
  """
  @spec http_options(keyword()) :: keyword()
  def http_options(cfg) do
    [
      http_1_options: [max_requests: cfg[:max_requests_per_connection] || 100],
      http_2_options: [enabled: false]
    ]
  end
end
