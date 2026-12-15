defmodule Heals.Policy do
  @moduledoc """
  `heals policy`: sign the healer's policy file, and check a signature.

      heals policy sign [--key <file>] [--out <file>] <policy.json>
      heals policy verify [--pub <file>] [--sig <file>] <policy.json>

  The healer takes its policy file (`HEALS_POLICY_FILE`) only with a valid
  signature by the operator's policy key (`Healer.Healing.PolicySignature`
  in the healer): ML-DSA-87, made once by `heals init`, its private half in
  `heals/ca/policy.key.json` (kept with the CA key, never given to the
  healer), its public half in `heals/healer/policy.pub.json`
  (`HEALS_POLICY_PUBKEY`). Signing is a deliberate act: after editing the
  policy, sign it, then have the healer read it again: `heals policy
  reload` (through the approvals API, with the `policy_reload` role, as
  `heals kill-switch` is; `Heals.CLI`), or a restart.

    * `sign` signs the file's exact bytes (after the context
      `"heals-policy-v1\\n"`, so no other heals signature passes for it)
      with `--key` (default `heals/ca/policy.key.json`) and writes the
      detached signature to `--out` (default `<policy.json>.sig`), 0644.
      It refuses a file that isn't a JSON object of at most 1 MiB; the
      healer checks the rest at start.
    * `verify` checks `--sig` (default `<policy.json>.sig`) against `--pub`
      (default `heals/healer/policy.pub.json`), as the healer does.

  The signature file:

      {"format": "heals-policy-signature-v1", "algorithm": "ml-dsa-87",
       "key_id": "policy", "key_sha256": "<SHA-256 of the raw public key, hex>",
       "signature": "<base64>"}
  """

  @context "heals-policy-v1\n"
  @format "heals-policy-signature-v1"
  @algorithm "ml-dsa-87"
  @max_file_bytes 1_048_576
  @max_sig_bytes 65_536
  @sig_keys ~w(format algorithm key_id key_sha256 signature)
  @default_key "heals/ca/policy.key.json"
  @default_pub "heals/healer/policy.pub.json"

  @switches [key: :string, out: :string, pub: :string, sig: :string]

  @doc "The switches `heals policy` takes."
  def switches, do: @switches

  @doc "Runs `heals policy sign|verify` with parsed options and arguments."
  @spec run([String.t()], keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run(["sign", file], opts), do: sign_file(file, opts[:key] || @default_key, opts[:out])

  def run(["verify", file], opts),
    do: verify_file(file, opts[:pub] || @default_pub, opts[:sig] || file <> ".sig")

  def run(_args, _opts),
    do:
      {:error,
       "usage: heals policy sign [--key <file>] [--out <file>] <policy.json>\n" <>
         "       heals policy verify [--pub <file>] [--sig <file>] <policy.json>"}

  # --- Keys -------------------------------------------------------------------

  @doc """
  A new policy key pair, as `HealProtocol.Keys` writes keys:
  `{private_json, public_json}` (the private one holds the public half too).
  """
  @spec new_key(String.t()) :: {String.t(), String.t()}
  def new_key(key_id \\ "policy") do
    {pub, priv} = :crypto.generate_key(:mldsa87, [])
    public = %{"key_id" => key_id, "algorithm" => @algorithm, "public" => Base.encode64(pub)}
    {JSON.encode!(Map.put(public, "private", Base.encode64(priv))), JSON.encode!(public)}
  end

  @doc "Reads a policy key file (private or public): `{:ok, key}` or `{:error, why}`."
  @spec read_key(Path.t(), :private | :public) :: {:ok, map()} | {:error, String.t()}
  def read_key(path, kind) do
    with {:ok, body} <- read(path, 65_536),
         {:ok, %{"key_id" => id, "algorithm" => @algorithm, "public" => pub} = json}
         when is_binary(id) <- decode(body),
         {:ok, pub} <- b64(pub),
         {:ok, priv} <- private(json, kind) do
      {:ok, %{key_id: id, public: pub, private: priv, sha256: fingerprint(pub)}}
    else
      {:error, why} when is_binary(why) -> {:error, why}
      _ -> {:error, "#{path}: not a heals #{@algorithm} #{kind} key file"}
    end
  end

  defp private(_json, :public), do: {:ok, nil}
  defp private(%{"private" => p}, :private), do: b64(p)
  defp private(_json, :private), do: :error

  defp b64(v) when is_binary(v) do
    case Base.decode64(v) do
      {:ok, bin} -> {:ok, bin}
      :error -> :error
    end
  end

  defp b64(_v), do: :error

  @doc "The SHA-256 of a raw public key, hex: how a policy key is named."
  @spec fingerprint(binary()) :: String.t()
  def fingerprint(public), do: Base.encode16(:crypto.hash(:sha256, public), case: :lower)

  # --- Signing ------------------------------------------------------------------

  @doc "The signature file's contents for a policy file's `bytes`, by `key`."
  @spec signature(binary(), map()) :: String.t()
  def signature(bytes, key) do
    sig = :crypto.sign(:mldsa87, :none, @context <> bytes, key.private)

    JSON.encode!(%{
      "format" => @format,
      "algorithm" => @algorithm,
      "key_id" => key.key_id,
      "key_sha256" => key.sha256,
      "signature" => Base.encode64(sig)
    }) <> "\n"
  end

  @doc """
  Whether `sig` (a signature file's contents) is a valid signature of
  `bytes` by `key` (`read_key/2`): `:ok` or `{:error, why}`, as the healer
  decides.
  """
  @spec check(binary(), binary(), map()) :: :ok | {:error, String.t()}
  def check(bytes, sig, key) do
    with {:ok, s} <- decode_sig(sig) do
      cond do
        s["key_sha256"] != key.sha256 ->
          {:error, "signed by another key (#{short(s["key_sha256"])}) than #{short(key.sha256)}"}

        s["key_id"] != key.key_id ->
          {:error, "the signature's key_id is not the key's"}

        not valid?(bytes, s["signature"], key.public) ->
          {:error, "the signature doesn't verify: the file changed since it was signed"}

        true ->
          :ok
      end
    end
  end

  defp decode_sig(sig) do
    case decode(sig) do
      {:ok, s} ->
        cond do
          Enum.sort(Map.keys(s)) != Enum.sort(@sig_keys) ->
            {:error, "not a heals policy signature (#{Enum.join(@sig_keys, ", ")})"}

          s["format"] != @format or s["algorithm"] != @algorithm ->
            {:error, "not a #{@format} signature (#{@algorithm})"}

          not Enum.all?(@sig_keys, &is_binary(s[&1])) ->
            {:error, "not a heals policy signature (strings only)"}

          true ->
            {:ok, s}
        end

      _ ->
        {:error, "the signature file is not JSON"}
    end
  end

  defp valid?(bytes, b64, pub) do
    case Base.decode64(b64) do
      {:ok, sig} -> :crypto.verify(:mldsa87, :none, @context <> bytes, sig, pub)
      :error -> false
    end
  rescue
    _ -> false
  end

  @doc "The first 16 hex digits of a key's fingerprint."
  @spec short(term()) :: String.t()
  def short(fp) when is_binary(fp) and byte_size(fp) >= 16 do
    s = binary_part(fp, 0, 16)
    if Regex.match?(~r/\A[0-9a-f]{16}\z/, s), do: s, else: "?"
  end

  def short(_fp), do: "?"

  # --- Commands -------------------------------------------------------------------

  defp sign_file(file, key_path, out) do
    out = out || file <> ".sig"

    with {:ok, key} <- read_key(key_path, :private),
         {:ok, bytes} <- read(file, @max_file_bytes),
         :ok <- json_object(file, bytes),
         :ok <- write(out, signature(bytes, key)) do
      {:ok,
       "signed #{file} (sha256 #{sha(bytes)}) with policy key #{short(key.sha256)} " <>
         "(#{key_path}): #{out}\nThen load it. Compose: recreate the healer (docker compose -f compose.yaml " <>
         "-f compose.operator.yaml up -d --force-recreate healer). Kubernetes: update its " <>
         "ConfigMap (heals init again, kubectl apply k8s/heals-healer-policy.yaml), then " <>
         "heals policy reload."}
    end
  end

  defp verify_file(file, pub_path, sig_path) do
    with {:ok, key} <- read_key(pub_path, :public),
         {:ok, bytes} <- read(file, @max_file_bytes),
         {:ok, sig} <- read(sig_path, @max_sig_bytes) do
      case check(bytes, sig, key) do
        :ok ->
          {:ok,
           "#{file} (sha256 #{sha(bytes)}): signed by policy key #{short(key.sha256)} (#{pub_path})"}

        {:error, why} ->
          {:error, "#{sig_path}: #{why}"}
      end
    end
  end

  defp sha(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp json_object(file, bytes) do
    case decode(bytes) do
      {:ok, %{}} -> :ok
      _ -> {:error, "#{file}: not a JSON object; not signed"}
    end
  end

  defp decode(bytes) do
    case JSON.decode(bytes) do
      {:ok, %{} = m} -> {:ok, m}
      _ -> :error
    end
  end

  defp read(path, max) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size <= max ->
        case File.read(path) do
          {:ok, bytes} -> {:ok, bytes}
          {:error, why} -> {:error, "can't read #{path}: #{:file.format_error(why)}"}
        end

      {:ok, %{type: :regular}} ->
        {:error, "#{path}: larger than #{max} bytes"}

      {:ok, %{type: type}} ->
        {:error, "#{path}: not a regular file (#{type})"}

      {:error, why} ->
        {:error, "can't read #{path}: #{:file.format_error(why)}"}
    end
  end

  # Written next to the target and renamed over it: never half a signature.
  defp write(path, body) do
    tmp = "#{path}.#{Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)}.tmp"

    result =
      with :ok <- File.write(tmp, body, [:exclusive]),
           :ok <- File.chmod(tmp, 0o644),
           do: File.rename(tmp, path)

    File.rm(tmp)

    case result do
      :ok -> :ok
      {:error, why} -> {:error, "can't write #{path}: #{:file.format_error(why)}"}
    end
  end
end
