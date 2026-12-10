defmodule HealProtocol do
  @moduledoc """
  The heals probe protocol, v1, for Elixir (`docs/14-protocol.md`).

    * `Heals.V1.*`: messages generated from `protocol/heals/v1/probe.proto`.
      Don't edit them; run `protocol/gen.sh`.
    * `HealProtocol.Convert`: between `HealCore` types and wire messages.
    * `HealProtocol.Envelope`: signing and verification of treatment steps
      (ML-DSA-87 by default; algorithm-agile).
    * `HealProtocol.TLS`: the TLS 1.3 profile with hybrid post-quantum key exchange.
    * `HealProtocol.Admission`: the ordered checks a probe runs before any remedy.
  """

  @version "1.1"

  @doc "The protocol version this library speaks."
  @spec version() :: String.t()
  def version, do: @version

  @doc "Whether a peer's `protocol_version` is compatible (same major version)."
  @spec compatible?(String.t()) :: boolean()
  def compatible?(peer) when is_binary(peer) do
    [major | _] = String.split(peer, ".", parts: 2)
    [ours | _] = String.split(@version, ".", parts: 2)
    major != "" and major == ours
  end
end
