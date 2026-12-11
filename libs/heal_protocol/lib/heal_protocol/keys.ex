defmodule HealProtocol.Keys do
  @moduledoc """
  Treatment signing keys on disk, as small JSON files.

    * The **private** file stays with the healer (mode 0600):
      `{"key_id", "algorithm", "public", "private"}`.
    * The **public** file is what each probe pins:
      `{"key_id", "algorithm", "public"}`.

  Keys are base64. The algorithm is one of `HealProtocol.Envelope`'s names
  (`"ml-dsa-87"` by default), and the probe holds the healer to it.
  """

  alias HealProtocol.Envelope

  @doc "Generates a key pair and writes the private and public files."
  @spec generate(Path.t(), Path.t(), String.t(), Envelope.algorithm()) :: :ok | {:error, term()}
  def generate(private_path, public_path, key_id, alg \\ :ml_dsa_87) do
    pair = Envelope.generate_keypair(alg)

    with :ok <- restrict(private_path),
         :ok <-
           write(
             private_path,
             Map.put(public_json(key_id, pair), "private", Base.encode64(pair.private))
           ) do
      write(public_path, public_json(key_id, pair))
    end
  end

  # The private file is mode 0600 before the key is written to it: created
  # empty (or truncated), restricted, and only then filled.
  defp restrict(path) do
    File.mkdir_p!(Path.dirname(path))

    case File.open(path, [:write, :exclusive]) do
      {:ok, io} -> File.close(io)
      {:error, :eexist} -> File.write(path, "")
      {:error, _} = e -> e
    end
    |> case do
      :ok -> File.chmod(path, 0o600)
      e -> e
    end
  end

  @doc "Reads a private key file: `{key_id, keypair}`."
  @spec read_private(Path.t()) :: {:ok, {String.t(), Envelope.keypair()}} | {:error, term()}
  def read_private(path) do
    with {:ok, json} <- read(path),
         {:ok, alg} <- algorithm(json["algorithm"]),
         {:ok, public} <- b64(json["public"]),
         {:ok, private} <- b64(json["private"]),
         true <- is_binary(json["key_id"]) || {:error, :missing_key_id} do
      {:ok, {json["key_id"], %{algorithm: alg, public: public, private: private}}}
    end
  end

  @doc "Reads public key files into the pinned-keys map that admission takes."
  @spec read_pinned([Path.t()]) :: {:ok, Envelope.pinned()} | {:error, term()}
  def read_pinned(paths) do
    Enum.reduce_while(paths, {:ok, %{}}, fn path, {:ok, acc} ->
      with {:ok, json} <- read(path),
           {:ok, alg} <- algorithm(json["algorithm"]),
           {:ok, public} <- b64(json["public"]),
           true <- is_binary(json["key_id"]) || {:error, {:missing_key_id, path}} do
        {:cont, {:ok, Map.put(acc, json["key_id"], %{algorithm: alg, public: public})}}
      else
        {:error, reason} -> {:halt, {:error, {path, reason}}}
      end
    end)
  end

  defp public_json(key_id, pair),
    do: %{
      "key_id" => key_id,
      "algorithm" => Envelope.name(pair.algorithm),
      "public" => Base.encode64(pair.public)
    }

  defp write(path, json) do
    File.mkdir_p!(Path.dirname(path))
    File.write(path, Jason.encode!(json, pretty: true))
  end

  defp read(path) do
    with {:ok, body} <- File.read(path), do: Jason.decode(body)
  end

  defp algorithm(name) do
    case Envelope.algorithm(name) do
      {:ok, alg} -> {:ok, alg}
      :error -> {:error, {:unknown_algorithm, name}}
    end
  end

  defp b64(v) when is_binary(v) do
    case Base.decode64(v) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, :bad_base64}
    end
  end

  defp b64(_), do: {:error, :missing_key}
end
