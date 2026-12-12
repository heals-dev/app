defmodule Healer.ProbeLink.TLS do
  @moduledoc """
  Transport settings for the ProbeLink endpoint.

  With `tls: [certfile: ..., keyfile: ..., cacertfile: ...]` the endpoint
  requires mutual TLS: every probe must present a certificate signed by the
  CA, and its identity comes from that certificate (`Healer.ProbeLink.Identity`).
  The protocol profile is `HealProtocol.TLS`: TLS 1.3 only, AES-256-GCM,
  hybrid post-quantum key exchange (P-384 + ML-KEM-1024) first.

  Without TLS nothing proves who a probe is, so plaintext is an explicit
  opt-in (`insecure_loopback: true`, `HEALS_INSECURE_LOOPBACK=1`), and only on
  a loopback address. Anything else refuses to start, so an unauthenticated
  port is never opened by accident. In that mode the policy gate only suggests
  treatments (`acting?/1`) unless `insecure_loopback_act: true` too.
  """

  alias Healer.ProbeLink.Connections
  alias Healer.ProbeLink.Identity

  @doc "Adapter options for `GRPC.Server.Supervisor`, or an error explaining the refusal."
  @spec adapter_opts(keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def adapter_opts(cfg) do
    ip = Keyword.fetch!(cfg, :ip)

    case cfg[:tls] do
      nil ->
        cond do
          not loopback?(ip) ->
            {:error,
             "ProbeLink without TLS may only bind to loopback, not #{:inet.ntoa(ip)}: configure tls"}

          cfg[:insecure_loopback] != true ->
            {:error,
             "ProbeLink without TLS can't tell probes apart: configure tls, or set " <>
               "HEALS_INSECURE_LOOPBACK=1 (insecure_loopback: true) for local development"}

          true ->
            {:ok, [ip: ip]}
        end

      tls when is_list(tls) ->
        domain = cfg[:trust_domain] || "heals.dev"
        unmatchable = Identity.unmatchable_deny_ids(cfg[:deny_ids] || [], domain)
        tls_opts(ip, tls, unmatchable, domain)
    end
  end

  # Every deny list entry names an identity a probe could have: a typo
  # that would revoke nothing stops the healer instead.
  defp tls_opts(_ip, _tls, [_ | _] = unmatchable, domain) do
    {:error,
     "HEALS_DENY_IDS: #{Enum.map_join(unmatchable, ", ", &inspect/1)} can't match a probe " <>
       "certificate: a probe is spiffe://#{domain}/patient/<name> or /probe/<id>"}
  end

  defp tls_opts(ip, tls, [], _domain) do
    ssl =
      [
        certfile: Keyword.fetch!(tls, :certfile),
        keyfile: Keyword.fetch!(tls, :keyfile),
        cacertfile: Keyword.fetch!(tls, :cacertfile),
        verify: :verify_peer,
        fail_if_no_peer_cert: true,
        # OTP's own checks, and at most max_connections_per_peer
        # connections per certificate (Healer.ProbeLink.Connections).
        verify_fun: Connections.verify_fun(),
        # OTP logs each failed handshake (notice), before any
        # authentication: anyone could fill the log at the rate they fail.
        log_level: :error
      ] ++ HealProtocol.TLS.ssl_opts()

    {:ok, [ip: ip, cred: GRPC.Credential.new(ssl: ssl)]}
  end

  @doc """
  Whether treatments may run without a human for probes on this link:
  always with TLS; on a plaintext link only with `insecure_loopback_act: true`.
  """
  @spec acting?(keyword()) :: boolean()
  def acting?(cfg), do: is_list(cfg[:tls]) or cfg[:insecure_loopback_act] == true

  @doc false
  def loopback?({127, _, _, _}), do: true
  def loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def loopback?(_), do: false
end
