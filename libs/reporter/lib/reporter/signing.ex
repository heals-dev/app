# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Signing do
  @moduledoc """
  The install's enrolment key: an Ed25519 key pair. The public half is published
  in a DNS TXT record at `_heals.<domain>` as `heals-key=<base64 public key>`,
  which is how a verified install proves it controls its domain. Each entry is
  signed with the private half.

  Headers for a signed entry:

    * `x-heals-key-id`: the key ID, the first 8 bytes of SHA-256 of the public key, in hex.
    * `x-heals-signature`: the base64 Ed25519 signature over the body.

  The key file holds both halves as JSON, and is written with mode 0600.
  """

  @doc "Generates a key pair. Returns the public and private halves as base64."
  def generate do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    %{public_key: Base.encode64(pub), private_key: Base.encode64(priv)}
  end

  @doc "The key ID for a base64 public key."
  def key_id(public_key_b64) do
    public_key_b64
    |> Base.decode64!()
    |> then(&:crypto.hash(:sha256, &1))
    |> binary_part(0, 8)
    |> Base.encode16(case: :lower)
  end

  @doc "The TXT record value for a base64 public key."
  def txt_record(public_key_b64), do: "heals-key=" <> public_key_b64

  @doc "The base64 Ed25519 signature of a body."
  def sign(private_key_b64, body) do
    priv = Base.decode64!(private_key_b64)
    :crypto.sign(:eddsa, :none, body, [priv, :ed25519]) |> Base.encode64()
  end

  @doc "Checks a signature. Used by tests, and by anything that verifies entries."
  def verify?(public_key_b64, body, signature_b64) do
    pub = Base.decode64!(public_key_b64)
    sig = Base.decode64!(signature_b64)
    :crypto.verify(:eddsa, :none, body, sig, [pub, :ed25519])
  rescue
    _ -> false
  end

  @doc "Writes a key file with mode 0600. Refuses to overwrite an existing file."
  def write_key_file(path, %{} = keys) do
    if File.exists?(path) do
      {:error, :exists}
    else
      File.write!(path, JSON.encode!(keys))
      File.chmod!(path, 0o600)
      :ok
    end
  end

  @doc "Reads a key file written by `write_key_file/2`."
  def read_key_file(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"public_key" => pub, "private_key" => priv}} <- JSON.decode(text) do
      {:ok, %{public_key: pub, private_key: priv}}
    else
      _ -> {:error, :bad_key_file}
    end
  end

  @doc "Headers for a body, given the key pair."
  def headers(body, %{public_key: pub, private_key: priv}) do
    [{"x-heals-key-id", key_id(pub)}, {"x-heals-signature", sign(priv, body)}]
  end
end
