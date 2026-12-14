defmodule Healer.Healing.PolicySignature do
  @moduledoc """
  The policy file's signature (`Healer.Healing.PolicyFile`): the healer
  takes a policy only when it is signed by the operator's policy key, a key
  of its own that never comes near the healer, so neither a write to the
  healer's config folder (or its ConfigMap) nor the database is enough to
  change what heals may do.

    * **The key** is ML-DSA-87, in `HealProtocol.Keys`' files: `heals init`
      makes it once, the private half in `ca/policy.key.json` (with the CA
      key: never given to the healer), the public half in
      `healer/policy.pub.json`, which the healer pins
      (`HEALS_POLICY_PUBKEY`). It must not be the healer's own step-signing
      key: that one lives on the healer.
    * **The signature** is detached, in `<file>.sig`, over the exact bytes
      of the file, with a context of its own: the message signed is
      `"heals-policy-v1\\n"` followed by the file (OTP's ML-DSA takes no
      context string). A treatment step's signature (over a serialized
      `TreatmentStep`, by another key) can't pass for a policy's, nor the
      other way round.

            {
              "format": "heals-policy-signature-v1",
              "algorithm": "ml-dsa-87",
              "key_id": "policy",
              "key_sha256": "<SHA-256 of the raw public key, hex>",
              "signature": "<base64>"
            }

      `heals policy sign` writes it; `heals policy verify` checks one.

  Every check names what is wrong and never a value from the files.
  """

  alias HealProtocol.Keys

  @context "heals-policy-v1\n"
  @format "heals-policy-signature-v1"
  @algorithm "ml-dsa-87"
  @max_sig_bytes 65_536
  @sig_keys ~w(format algorithm key_id key_sha256 signature)

  @type public :: %{key_id: String.t(), public: binary(), sha256: String.t()}

  @doc "The bytes signed for a policy file's bytes: the context, then the file."
  @spec message(binary()) :: binary()
  def message(bytes) when is_binary(bytes), do: @context <> bytes

  @doc "The SHA-256 of a raw public key, hex: how a policy key is named."
  @spec fingerprint(binary()) :: String.t()
  def fingerprint(public), do: Base.encode16(:crypto.hash(:sha256, public), case: :lower)

  @doc "Where a policy file's signature is: `<file>.sig`."
  @spec sig_path(Path.t()) :: Path.t()
  def sig_path(path), do: path <> ".sig"

  @doc """
  Reads the policy public key the healer pins (`HEALS_POLICY_PUBKEY`): an
  ML-DSA-87 public key file, which must not be the healer's own
  step-signing key (`own`, its raw public key, or nil).
  """
  @spec read_public(Path.t() | nil, binary() | nil) :: {:ok, public()} | {:error, String.t()}
  def read_public(nil, _own),
    do:
      {:error,
       "HEALS_POLICY_PUBKEY is not set: the healer takes a policy file only with the " <>
         "operator's policy public key (heals init writes healer/policy.pub.json)"}

  def read_public(path, own) when is_binary(path) do
    case Keys.read_pinned([path]) do
      {:ok, keys} ->
        [{key_id, %{algorithm: alg, public: pub}}] = Map.to_list(keys)

        cond do
          alg != :ml_dsa_87 ->
            {:error, "policy public key #{path}: must be #{@algorithm}"}

          own != nil and pub == own ->
            {:error,
             "policy public key #{path}: is the healer's own step-signing key; the policy " <>
               "key must be the operator's (heals init makes ca/policy.key.json)"}

          true ->
            {:ok, %{key_id: key_id, public: pub, sha256: fingerprint(pub)}}
        end

      {:error, {_path, why}} ->
        {:error, "policy public key #{path}: #{reason(why)}"}
    end
  end

  def read_public(_path, _own), do: {:error, "policy_pubkey must be a path"}

  defp reason(:enoent), do: "no such file"
  defp reason(_why), do: "not a heals public key file (key_id, algorithm, public)"

  @doc "Reads `<file>.sig` (a regular file of at most #{65_536} bytes)."
  @spec read_sig(Path.t()) :: {:ok, binary()} | {:error, String.t()}
  def read_sig(path) do
    sig = sig_path(path)

    # Read to one byte past the bound, so a file that grows after the stat
    # is still refused.
    with {:ok, %{type: :regular}} <- File.stat(sig),
         {:ok, bytes} <- File.open(sig, [:read, :binary], &IO.binread(&1, @max_sig_bytes + 1)) do
      cond do
        not is_binary(bytes) ->
          {:ok, ""}

        byte_size(bytes) > @max_sig_bytes ->
          {:error, "#{sig}: larger than #{@max_sig_bytes} bytes"}

        true ->
          {:ok, bytes}
      end
    else
      {:ok, %{type: type}} ->
        {:error, "#{sig}: not a regular file (#{type})"}

      {:error, :enoent} ->
        {:error, "#{sig}: no signature: sign the policy with heals policy sign"}

      {:error, why} ->
        {:error, "#{sig}: #{why |> :file.format_error() |> to_string()}"}
    end
  end

  @doc """
  Verifies the signature `sig` (the `.sig` file's bytes) of a policy
  file's `bytes` against the pinned key: `:ok` or `{:error, why}`.
  """
  @spec verify(binary(), binary(), public()) :: :ok | {:error, String.t()}
  def verify(bytes, sig, %{public: pub, sha256: fp, key_id: key_id}) do
    with {:ok, s} <- decode(sig) do
      cond do
        s["key_sha256"] != fp ->
          {:error,
           "signed by another key (#{short(s["key_sha256"])}) than the one the healer pins " <>
             "(#{short(fp)}, HEALS_POLICY_PUBKEY)"}

        s["key_id"] != key_id ->
          {:error, "the signature's key_id is not the pinned key's"}

        not valid?(bytes, s["signature"], pub) ->
          {:error,
           "the signature doesn't verify: the file changed since it was signed (sign it again " <>
             "with heals policy sign)"}

        true ->
          :ok
      end
    end
  end

  defp decode(sig) do
    case JSON.decode(sig) do
      {:ok, %{} = s} ->
        cond do
          Map.keys(s) |> Enum.sort() != Enum.sort(@sig_keys) ->
            {:error, "the signature file must hold exactly #{Enum.join(@sig_keys, ", ")}"}

          s["format"] != @format ->
            {:error, "the signature file is not #{@format}"}

          s["algorithm"] != @algorithm ->
            {:error, "the signature must be #{@algorithm}"}

          not Enum.all?(@sig_keys, &is_binary(s[&1])) ->
            {:error, "the signature file's values must be strings"}

          true ->
            {:ok, s}
        end

      _ ->
        {:error, "the signature file is not JSON"}
    end
  end

  defp valid?(bytes, b64, pub) do
    case Base.decode64(b64) do
      {:ok, sig} -> :crypto.verify(:mldsa87, :none, message(bytes), sig, pub)
      :error -> false
    end
  rescue
    _ -> false
  end

  @doc "The first 16 hex digits of a fingerprint, as heals doctor shows it."
  @spec short(term()) :: String.t()
  def short(fp) when is_binary(fp) and byte_size(fp) >= 16 do
    short = binary_part(fp, 0, 16)
    if Regex.match?(~r/\A[0-9a-f]{16}\z/, short), do: short, else: "?"
  end

  def short(_fp), do: "?"
end
