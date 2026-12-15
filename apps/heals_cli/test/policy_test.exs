defmodule Heals.PolicyTest do
  use ExUnit.Case, async: true

  alias Heals.{CLI, Policy}

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "heals-policy-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {private, public} = Policy.new_key()
    key = Path.join(dir, "policy.key.json")
    pub = Path.join(dir, "policy.pub.json")
    File.write!(key, private)
    File.write!(pub, public)
    file = Path.join(dir, "policy.json")
    File.write!(file, ~s({"modes": {"checkout": "assist"}}\n))
    %{dir: dir, key: key, pub: pub, policy: file}
  end

  defp heals(argv), do: CLI.run(["policy" | argv], %{}, nil, %{})

  test "sign, then verify: a round trip", ctx do
    assert {:ok, text} = heals(["sign", "--key", ctx.key, ctx.policy])
    assert text =~ "signed #{ctx.policy} (sha256 "
    assert text =~ ": #{ctx.policy}.sig"
    # How to load it, as heals init says it.
    assert text =~ "up -d --force-recreate healer). Kubernetes: update its ConfigMap"
    assert text =~ "then heals policy reload."
    sig = JSON.decode!(File.read!(ctx.policy <> ".sig"))
    {:ok, k} = Policy.read_key(ctx.pub, :public)

    assert %{
             "format" => "heals-policy-signature-v1",
             "algorithm" => "ml-dsa-87",
             "key_id" => "policy",
             "key_sha256" => fp,
             "signature" => _
           } = sig

    assert fp == k.sha256
    assert {:ok, text} = heals(["verify", "--pub", ctx.pub, ctx.policy])
    assert text =~ "signed by policy key #{binary_part(fp, 0, 16)}"
  end

  test "--out writes the signature elsewhere; --sig reads it", ctx do
    out = Path.join(ctx.dir, "elsewhere.sig")
    assert {:ok, _} = heals(["sign", "--key", ctx.key, "--out", out, ctx.policy])
    refute File.exists?(ctx.policy <> ".sig")
    assert {:ok, _} = heals(["verify", "--pub", ctx.pub, "--sig", out, ctx.policy])
  end

  test "a changed byte, another key, a step-style signature: refused", ctx do
    assert {:ok, _} = heals(["sign", "--key", ctx.key, ctx.policy])
    good = File.read!(ctx.policy)

    File.write!(ctx.policy, String.replace(good, "assist", "autopil"))
    assert {:error, text} = heals(["verify", "--pub", ctx.pub, ctx.policy])
    assert text =~ "doesn't verify"
    File.write!(ctx.policy, good)

    {_private, other} = Policy.new_key()
    other_pub = Path.join(ctx.dir, "other.pub.json")
    File.write!(other_pub, other)
    assert {:error, text} = heals(["verify", "--pub", other_pub, ctx.policy])
    assert text =~ "signed by another key"

    # Signed without the policy context (as a treatment step is): refused.
    {:ok, k} = Policy.read_key(ctx.key, :private)
    raw = :crypto.sign(:mldsa87, :none, good, k.private)
    sig = JSON.decode!(File.read!(ctx.policy <> ".sig"))
    File.write!(ctx.policy <> ".sig", JSON.encode!(%{sig | "signature" => Base.encode64(raw)}))
    assert {:error, text} = heals(["verify", "--pub", ctx.pub, ctx.policy])
    assert text =~ "doesn't verify"
  end

  test "what can't be signed or verified", ctx do
    File.write!(ctx.policy, "[1]")
    assert {:error, text} = heals(["sign", "--key", ctx.key, ctx.policy])
    assert text =~ "not a JSON object; not signed"
    refute File.exists?(ctx.policy <> ".sig")

    assert {:error, text} = heals(["sign", "--key", ctx.pub, ctx.policy])
    assert text =~ "not a heals ml-dsa-87 private key file"

    assert {:error, text} = heals(["sign", "--key", Path.join(ctx.dir, "none"), ctx.policy])
    assert text =~ "can't read"

    File.write!(ctx.policy, "{}")
    assert {:error, text} = heals(["verify", "--pub", ctx.pub, ctx.policy])
    assert text =~ "can't read #{ctx.policy}.sig"

    File.write!(ctx.policy <> ".sig", ~s({"format": "x"}))
    assert {:error, text} = heals(["verify", "--pub", ctx.pub, ctx.policy])
    assert text =~ "not a heals policy signature"

    File.write!(ctx.policy <> ".sig", "nope")
    assert {:error, text} = heals(["verify", "--pub", ctx.pub, ctx.policy])
    assert text =~ "not JSON"

    assert {:error, "usage: heals policy sign" <> _} = heals(["sign"])
    assert {:error, "unknown option --x" <> _} = heals(["sign", "--x", "y", ctx.policy])
  end
end
