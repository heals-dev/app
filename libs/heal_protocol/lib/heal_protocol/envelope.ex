defmodule HealProtocol.Envelope do
  @moduledoc """
  Signing and verification of treatment steps, with algorithm agility.

  | Algorithm | Name on the wire | Status |
  |-----------|------------------|--------|
  | ML-DSA-87 (FIPS 204) | `ml-dsa-87` | CNSA 2.0; the default |
  | ECDSA P-384 with SHA-384 | `ecdsa-p384-sha384` | CNSA 1.0; interim |
  | Ed25519 | `ed25519` | legacy; refused unless explicitly allowed |

  See NSA PP-26-4956 and `heals-dev/docs: 15-cryptography.md`.

  A probe pins each healer key **with its algorithm**:
  `%{key_id => %{algorithm: :ml_dsa_87, public: binary}}`. An envelope must
  name the same algorithm as its pinned key, so a forged envelope can't make
  a probe verify with a weaker algorithm than the one it pinned.

  The healer signs the serialized `Heals.V1.TreatmentStep`. Signing keys are
  separate from TLS keys, so a relay that forwards streams can't forge
  treatments.
  """

  alias Heals.V1.{SignedEnvelope, TreatmentStep}

  @type algorithm :: :ml_dsa_87 | :ecdsa_p384_sha384 | :ed25519
  @type keypair :: %{algorithm: algorithm(), public: binary(), private: binary()}
  @type pinned :: %{String.t() => %{algorithm: algorithm(), public: binary()}}

  @names %{ml_dsa_87: "ml-dsa-87", ecdsa_p384_sha384: "ecdsa-p384-sha384", ed25519: "ed25519"}
  @by_name Map.new(@names, fn {k, v} -> {v, k} end)

  @default_allowed [:ml_dsa_87, :ecdsa_p384_sha384]

  @doc "The algorithm for a wire name, e.g. `\"ml-dsa-87\"`."
  @spec algorithm(String.t()) :: {:ok, algorithm()} | :error
  def algorithm(name) when is_binary(name), do: Map.fetch(@by_name, name)
  def algorithm(_), do: :error

  @doc "Algorithms accepted unless a probe configures otherwise (CNSA 2.0 and 1.0)."
  @spec default_allowed() :: [algorithm()]
  def default_allowed, do: @default_allowed

  @doc "The wire name of an algorithm."
  @spec name(algorithm()) :: String.t()
  def name(alg), do: Map.fetch!(@names, alg)

  @doc "A fresh key pair. ML-DSA-87 unless another algorithm is asked for."
  @spec generate_keypair(algorithm()) :: keypair()
  def generate_keypair(alg \\ :ml_dsa_87)

  def generate_keypair(:ml_dsa_87) do
    {pub, priv} = :crypto.generate_key(:mldsa87, [])
    %{algorithm: :ml_dsa_87, public: pub, private: priv}
  end

  def generate_keypair(:ecdsa_p384_sha384) do
    {pub, priv} = :crypto.generate_key(:ecdh, :secp384r1)
    %{algorithm: :ecdsa_p384_sha384, public: pub, private: priv}
  end

  def generate_keypair(:ed25519) do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    %{algorithm: :ed25519, public: pub, private: priv}
  end

  @doc "Serializes and signs a step with `keypair`."
  @spec sign(TreatmentStep.t(), String.t(), keypair()) :: SignedEnvelope.t()
  def sign(%TreatmentStep{} = step, key_id, %{algorithm: alg, private: priv})
      when is_binary(key_id) do
    payload = TreatmentStep.encode(step)

    %SignedEnvelope{
      payload: payload,
      key_id: key_id,
      signature: do_sign(alg, payload, priv),
      algorithm: name(alg)
    }
  end

  @doc """
  Verifies an envelope against pinned keys and decodes the step.

  Fails with `{:error, :bad_signature}` for any of: unknown key id, an
  algorithm that differs from the pinned one or isn't allowed, a bad
  signature, or a payload that doesn't decode. The probe learns nothing more,
  and neither does an attacker.
  """
  @spec verify(SignedEnvelope.t(), pinned(), [algorithm()]) ::
          {:ok, TreatmentStep.t()} | {:error, :bad_signature}
  def verify(envelope, keys, allowed \\ @default_allowed)

  def verify(
        %SignedEnvelope{payload: payload, key_id: key_id, signature: sig, algorithm: name},
        keys,
        allowed
      ) do
    with {:ok, %{algorithm: alg, public: pub}} <- Map.fetch(keys, key_id),
         {:ok, ^alg} <- Map.fetch(@by_name, name),
         true <- alg in allowed,
         true <- do_verify(alg, payload, sig, pub),
         {:ok, step} <- decode_step(payload) do
      {:ok, step}
    else
      _ -> {:error, :bad_signature}
    end
  end

  def verify(_other, _keys, _allowed), do: {:error, :bad_signature}

  defp do_sign(:ml_dsa_87, payload, priv), do: :crypto.sign(:mldsa87, :none, payload, priv)

  defp do_sign(:ecdsa_p384_sha384, payload, priv),
    do: :crypto.sign(:ecdsa, :sha384, payload, [priv, :secp384r1])

  defp do_sign(:ed25519, payload, priv),
    do: :crypto.sign(:eddsa, :none, payload, [priv, :ed25519])

  defp do_verify(alg, payload, sig, pub) do
    case alg do
      :ml_dsa_87 ->
        :crypto.verify(:mldsa87, :none, payload, sig, pub)

      :ecdsa_p384_sha384 ->
        :crypto.verify(:ecdsa, :sha384, payload, sig, [pub, :secp384r1])

      :ed25519 ->
        byte_size(sig) == 64 and :crypto.verify(:eddsa, :none, payload, sig, [pub, :ed25519])
    end
  rescue
    _ -> false
  end

  @doc """
  Decodes a serialized `TreatmentStep`, after `HealProtocol.WireCheck` has
  walked it, so the bytes of an envelope (which the link's own check sees
  only as one `bytes` field) can't make the decoder do quadratic work.
  `:error` for a payload past the bounds or not valid protobuf.

  Decode an unverified payload only when its ids are needed for a reply;
  `verify/3` checks the signature over the raw bytes first.
  """
  @spec decode_step(binary()) :: {:ok, TreatmentStep.t()} | :error
  def decode_step(payload) when is_binary(payload) do
    case HealProtocol.WireCheck.check(TreatmentStep, payload) do
      :ok -> decode(payload)
      _ -> :error
    end
  end

  def decode_step(_), do: :error

  defp decode(payload) do
    {:ok, TreatmentStep.decode(payload)}
  rescue
    _ -> :error
  end
end
