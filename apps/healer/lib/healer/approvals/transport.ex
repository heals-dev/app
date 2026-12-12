defmodule Healer.Approvals.Transport do
  @moduledoc """
  How the approvals API listens (`config :healer, :approvals_api`).

  With `tls: [certfile: ..., keyfile: ...]` it serves HTTPS with the heals
  TLS profile (`HealProtocol.TLS`: TLS 1.3 only, AES-256-GCM, hybrid
  post-quantum key exchange first); `HEALS_APPROVALS_TLS_CERT/KEY`, or the
  HTTP ingest's certificate when those aren't set. Without TLS it may only
  bind to loopback, like HTTP ingest and the probe link: a personal token
  sent in plaintext over a network would be worthless. Every request but
  `/healthz` and the signed webhook callback needs a personal token.
  """

  alias Healer.HTTP.Forwarded
  alias Healer.Ingest.Transport, as: Listener
  alias Healer.ProbeLink.TLS

  @doc "Bandit options for this config, or why the healer refuses to start."
  @spec bandit_opts(keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def bandit_opts(cfg) do
    with :ok <- Forwarded.validate(cfg), do: listen(cfg)
  end

  defp listen(cfg) do
    ip = Keyword.fetch!(cfg, :ip)

    base =
      [plug: Healer.Approvals.Router, ip: ip, port: Keyword.fetch!(cfg, :port)] ++
        Listener.http_options(cfg)

    case cfg[:tls] do
      nil ->
        if TLS.loopback?(ip),
          do: {:ok, base ++ [thousand_island_options: Listener.limits(cfg, :approvals_api)]},
          else:
            {:error,
             "the approvals API without TLS may only bind to loopback, not #{:inet.ntoa(ip)}: " <>
               "set HEALS_APPROVALS_TLS_CERT and HEALS_APPROVALS_TLS_KEY"}

      tls when is_list(tls) ->
        {:ok,
         base ++
           [
             scheme: :https,
             certfile: Keyword.fetch!(tls, :certfile),
             keyfile: Keyword.fetch!(tls, :keyfile),
             thousand_island_options:
               Listener.limits(cfg, :approvals_api, HealProtocol.TLS.ssl_opts())
           ]}
    end
  end
end
