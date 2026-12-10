defmodule HealProtocol.Envelope do
  @moduledoc """
  Ed25519 signing and verification of treatment steps.

  The healer signs the serialized `Heals.V1.TreatmentStep`; the probe verifies
  the signature against keys it pinned at deploy time, identified by `key_id`.
  Signing keys are separate from TLS keys, so a relay that forwards streams
  can't forge treatments.
  """

  alias Heals.V1.{SignedEnvelope, TreatmentStep}

  @type keypair :: %{public: binary(), private: binary()}

  @doc "A fresh Ed25519 key pair."
  @spec generate_keypair() :: keypair()
  def generate_keypair do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    %{public: pub, private: priv}
  end

  @doc "The Ed25519 key pair for a 32-byte seed (used for test vectors)."
  @spec keypair_from_seed(<<_::256>>) :: keypair()
  def keypair_from_seed(<<_::256>> = seed) do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519, seed)
    %{public: pub, private: priv}
  end

  @doc "Serializes and signs a step."
  @spec sign(TreatmentStep.t(), String.t(), binary()) :: SignedEnvelope.t()
  def sign(%TreatmentStep{} = step, key_id, private_key) when is_binary(key_id) do
    payload = TreatmentStep.encode(step)
    sig = :crypto.sign(:eddsa, :none, payload, [private_key, :ed25519])
    %SignedEnvelope{payload: payload, key_id: key_id, signature: sig}
  end

  @doc """
  Verifies an envelope against pinned public keys (`%{key_id => public_key}`)
  and decodes the step. An unknown key id, a bad signature or a payload that
  doesn't decode are all `{:error, :bad_signature}`: the probe learns nothing
  more, and neither does an attacker.
  """
  @spec verify(SignedEnvelope.t(), %{String.t() => binary()}) ::
          {:ok, TreatmentStep.t()} | {:error, :bad_signature}
  def verify(%SignedEnvelope{payload: payload, key_id: key_id, signature: sig}, keys) do
    with {:ok, pub} <- Map.fetch(keys, key_id),
         true <- byte_size(sig) == 64,
         true <- :crypto.verify(:eddsa, :none, payload, sig, [pub, :ed25519]),
         {:ok, step} <- decode(payload) do
      {:ok, step}
    else
      _ -> {:error, :bad_signature}
    end
  end

  def verify(_other, _keys), do: {:error, :bad_signature}

  defp decode(payload) do
    {:ok, TreatmentStep.decode(payload)}
  rescue
    _ -> :error
  end
end
