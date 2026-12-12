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

  @doc """
  Generates a key pair and writes the private and public files.

  No one else can ever open the private file: it is written in a new folder
  that is the owner's only (0700) before the file exists, made 0600, and
  renamed over `private_path`. (Erlang can't give a mode when it creates a
  file, so a file made in place would be readable by others until a chmod,
  and a descriptor opened in that window would read the key written later.)
  A missing folder for it is made 0700.
  """
  @spec generate(Path.t(), Path.t(), String.t(), Envelope.algorithm()) :: :ok | {:error, term()}
  def generate(private_path, public_path, key_id, alg \\ :ml_dsa_87) do
    pair = Envelope.generate_keypair(alg)
    private = Map.put(public_json(key_id, pair), "private", Base.encode64(pair.private))

    with :ok <- write_private(private_path, Jason.encode!(private, pretty: true)) do
      write(public_path, public_json(key_id, pair))
    end
  end

  defp write_private(path, body) do
    dir = Path.dirname(path)
    private = Path.join(dir, ".#{Path.basename(path)}.#{random()}")
    tmp = Path.join(private, "key")

    result =
      with :ok <- mkdir_private(dir),
           :ok <- File.mkdir(private),
           :ok <- File.chmod(private, 0o700),
           :ok <- owner_only(private),
           # Exclusive: never a file (or link) someone else put there.
           :ok <- File.write(tmp, body, [:exclusive]),
           :ok <- File.chmod(tmp, 0o600) do
        File.rename(tmp, path)
      end

    File.rm(tmp)
    File.rmdir(private)
    result
  end

  # A folder made here is the owner's only; an existing one is left as it is.
  defp mkdir_private(dir) do
    if File.dir?(dir) do
      :ok
    else
      with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
    end
  end

  defp owner_only(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory, mode: mode}} when Bitwise.band(mode, 0o077) == 0 -> :ok
      {:ok, _} -> {:error, :eperm}
      error -> error
    end
  end

  defp random, do: 8 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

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

  # A file that doesn't parse is reported by position only: Jason's error
  # holds the whole input, which in a private key file is the key itself.
  defp read(path) do
    with {:ok, body} <- File.read(path) do
      case Jason.decode(body) do
        {:ok, json} when is_map(json) -> {:ok, json}
        {:ok, _} -> {:error, :not_an_object}
        {:error, %Jason.DecodeError{position: position}} -> {:error, {:invalid_json, position}}
      end
    end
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
