# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.SigningTest do
  use ExUnit.Case, async: true

  alias Reporter.Signing

  setup do
    dir = Path.join(System.tmp_dir!(), "signing-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {:ok, dir: dir}
  end

  test "a signature verifies with the public key, and not with another body", %{} do
    keys = Signing.generate()
    sig = Signing.sign(keys.private_key, "entry")
    assert Signing.verify?(keys.public_key, "entry", sig)
    refute Signing.verify?(keys.public_key, "entry!", sig)
    refute Signing.verify?(Signing.generate().public_key, "entry", sig)
  end

  test "the key ID is the first 8 bytes of SHA-256 of the public key, in hex", %{} do
    keys = Signing.generate()
    id = Signing.key_id(keys.public_key)
    assert byte_size(id) == 16
    assert id =~ ~r/^[0-9a-f]{16}$/
    expected = :crypto.hash(:sha256, Base.decode64!(keys.public_key)) |> binary_part(0, 8) |> Base.encode16(case: :lower)
    assert id == expected
  end

  test "the TXT record carries the public key only", %{} do
    keys = Signing.generate()
    assert Signing.txt_record(keys.public_key) == "heals-key=" <> keys.public_key
    refute Signing.txt_record(keys.public_key) =~ keys.private_key
  end

  test "a key file round-trips, is private, and is never overwritten", %{dir: dir} do
    path = Path.join(dir, "k.key")
    keys = Signing.generate()
    assert :ok = Signing.write_key_file(path, keys)
    assert {:ok, ^keys} = Signing.read_key_file(path)
    assert %File.Stat{mode: mode} = File.stat!(path)
    assert Bitwise.band(mode, 0o777) == 0o600
    assert {:error, :exists} = Signing.write_key_file(path, Signing.generate())
  end

  test "headers carry the key ID and a valid signature", %{} do
    keys = Signing.generate()
    [{"x-heals-key-id", id}, {"x-heals-signature", sig}] = Signing.headers("body", keys)
    assert id == Signing.key_id(keys.public_key)
    assert Signing.verify?(keys.public_key, "body", sig)
  end
end
