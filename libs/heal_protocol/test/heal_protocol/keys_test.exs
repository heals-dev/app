defmodule HealProtocol.KeysTest do
  use ExUnit.Case, async: true

  alias HealProtocol.{Envelope, Keys}
  alias Heals.V1.TreatmentStep

  setup do
    dir = Path.join(System.tmp_dir!(), "heals-keys-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{priv: Path.join(dir, "healer.key.json"), pub: Path.join(dir, "healer.pub.json")}
  end

  test "a generated key signs what the pinned public file verifies", %{priv: priv, pub: pub} do
    assert :ok = Keys.generate(priv, pub, "healer-1")
    assert {:ok, %{mode: mode}} = File.stat(priv)
    assert Bitwise.band(mode, 0o077) == 0

    {:ok, {"healer-1", pair}} = Keys.read_private(priv)
    {:ok, pinned} = Keys.read_pinned([pub])
    assert %{"healer-1" => %{algorithm: :ml_dsa_87}} = pinned
    refute File.read!(pub) =~ "private"

    envelope = Envelope.sign(%TreatmentStep{treatment_id: "t", patient: "p"}, "healer-1", pair)
    assert {:ok, %TreatmentStep{treatment_id: "t"}} = Envelope.verify(envelope, pinned)
  end

  test "an existing world-readable private file is restricted before the key goes in",
       %{priv: priv, pub: pub} do
    File.mkdir_p!(Path.dirname(priv))
    File.write!(priv, "old")
    File.chmod!(priv, 0o644)
    assert :ok = Keys.generate(priv, pub, "healer-2")
    assert {:ok, %{mode: mode}} = File.stat(priv)
    assert Bitwise.band(mode, 0o077) == 0
    assert {:ok, {"healer-2", _}} = Keys.read_private(priv)
  end

  test "a descriptor opened on the old file never reads the new key", %{priv: priv, pub: pub} do
    File.mkdir_p!(Path.dirname(priv))
    File.write!(priv, "old")
    File.chmod!(priv, 0o644)
    {:ok, early} = File.open(priv, [:read, :binary])

    assert :ok = Keys.generate(priv, pub, "healer-3")

    # The key went to a new file renamed into place, not into this inode.
    assert IO.binread(early, :eof) == "old"
    File.close(early)
    assert {:ok, {"healer-3", _}} = Keys.read_private(priv)

    # Nothing is left of the private folder it was written in.
    assert Enum.sort(File.ls!(Path.dirname(priv))) == ["healer.key.json", "healer.pub.json"]
  end

  test "a missing folder for the private key is made the owner's only", %{priv: priv, pub: pub} do
    priv = Path.join([Path.dirname(priv), "new", "healer.key.json"])
    assert :ok = Keys.generate(priv, pub, "healer-4")
    assert {:ok, %{mode: mode}} = File.stat(Path.dirname(priv))
    assert Bitwise.band(mode, 0o077) == 0
  end

  test "a private file in a directory that can't be written is an error", %{pub: pub} do
    assert {:error, _} = Keys.generate("/proc/heals-no/healer.key.json", pub, "k")
  rescue
    File.Error -> :ok
  end

  test "bad files are errors, not keys", %{pub: pub} do
    File.mkdir_p!(Path.dirname(pub))
    File.write!(pub, ~s({"key_id": "k", "algorithm": "rot13", "public": "AA=="}))
    assert {:error, {^pub, {:unknown_algorithm, "rot13"}}} = Keys.read_pinned([pub])
    assert {:error, _} = Keys.read_pinned(["/nonexistent.json"])
    assert {:error, _} = Keys.read_private("/nonexistent.json")
  end

  test "a key file that isn't JSON is an error that never holds its contents", %{priv: priv} do
    File.mkdir_p!(Path.dirname(priv))
    secret = Base.encode64("the private key itself")
    File.write!(priv, ~s({"key_id": "k", "private": "#{secret}" oops))

    assert {:error, {:invalid_json, position}} = Keys.read_private(priv)
    assert is_integer(position)
    refute inspect(Keys.read_private(priv)) =~ secret
    refute inspect(Keys.read_pinned([priv])) =~ secret

    File.write!(priv, Jason.encode!([secret]))
    assert {:error, :not_an_object} = Keys.read_private(priv)
  end
end
