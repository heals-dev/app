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

  @version "1.3"
  # The oldest probe protocol a healer serves: 1.3 binds every signed step to
  # its session, and an older probe would admit a step from another session.
  @min_served {1, 3}

  @doc "The protocol version this library speaks."
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  Whether a healer serves a probe that speaks `peer`: the same major version
  and at least 1.3, since older probes don't check a step's session.
  """
  @spec serves?(String.t()) :: boolean()
  def serves?(peer) when is_binary(peer) do
    case parse(peer) do
      {major, minor} -> {major, minor} >= @min_served and major == elem(@min_served, 0)
      nil -> false
    end
  end

  defp parse(v) do
    with [major, minor | _] <- String.split(v, ".") ++ ["0"],
         {ma, ""} <- Integer.parse(major),
         {mi, ""} <- Integer.parse(minor) do
      {ma, mi}
    else
      _ -> nil
    end
  end

  @doc "Whether a peer's `protocol_version` is compatible (same major version)."
  @spec compatible?(String.t()) :: boolean()
  def compatible?(peer) when is_binary(peer) do
    [major | _] = String.split(peer, ".", parts: 2)
    [ours | _] = String.split(@version, ".", parts: 2)
    major != "" and major == ours
  end
end
