defmodule Heals.InitTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Heals.CLI

  # init never asks on these: no terminal.
  @deps %{terminal?: false}

  setup do
    dir = Path.join(System.tmp_dir!(), "heals-init-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{out: Path.join(dir, "heals")}
  end

  defp init(argv, deps \\ @deps), do: CLI.run(["init" | argv], %{}, nil, deps)

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp openssl(args) do
    {out, 0} = System.cmd("openssl", args, stderr_to_stdout: true)
    out
  end

  defp all_files(out) do
    Path.wildcard(Path.join(out, "**/*"), match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, out))
    |> Enum.sort()
  end

  test "writes a CA, certificates, keys, tokens and the healer's environment", %{out: out} do
    assert {:ok, text} =
             init([
               "--out",
               out,
               "--yes",
               "--patient",
               "patient_zero",
               "--patient",
               "checkout",
               "--k8s",
               "--sender",
               "alertmanager:checkout,patient_zero",
               "--sender",
               "otel",
               "--approver",
               "alice:checkout/*=approve,*=deny",
               "--name",
               "healer.example.com",
               "--name",
               "10.0.0.5",
               "--database-url",
               "ecto://heals:pw@db:5432/heals",
               "--db-ca",
               "/etc/heals/db-ca.pem"
             ])

    assert text =~ "create healer/tls/healer.crt"
    assert text =~ ~r/ingest sender alertmanager \(checkout,patient_zero\) is ingest:[0-9a-f]{12}/

    assert all_files(out) == [
             "ca/ca.crt",
             "ca/ca.key",
             "healer.env",
             "healer/approvers.json",
             "healer/keys/healer.key.json",
             "healer/tls/ca.crt",
             "healer/tls/healer.crt",
             "healer/tls/healer.key",
             "heals-init.json",
             "keys/intent_log.key",
             "operator.env",
             "probes/ca.crt",
             "probes/healer.pub.json",
             "probes/patient-checkout.crt",
             "probes/patient-checkout.key",
             "probes/patient-patient_zero.crt",
             "probes/patient-patient_zero.key",
             "probes/probe-k8s.crt",
             "probes/probe-k8s.key",
             "tokens/approvers/alice.token",
             "tokens/ingest/alertmanager.token",
             "tokens/ingest/otel.token"
           ]

    # Every secret is the owner's only, every folder too.
    for f <- all_files(out) do
      secret? =
        String.ends_with?(f, [
          ".key",
          ".token",
          ".env",
          "key.json",
          "approvers.json",
          "heals-init.json"
        ]) and f != "operator.env"

      assert mode(Path.join(out, f)) == if(secret?, do: 0o600, else: 0o644), f
    end

    for d <- [out | Path.wildcard(Path.join(out, "*/"))],
        File.dir?(d),
        do: assert(mode(d) == 0o700)

    # The certificates: the CA signed them; the names and identities.
    ca = Path.join(out, "ca/ca.crt")
    healer = Path.join(out, "healer/tls/healer.crt")

    assert openssl(["verify", "-CAfile", ca, healer, Path.join(out, "probes/probe-k8s.crt")]) =~
             "OK"

    sans = openssl(["x509", "-in", healer, "-noout", "-ext", "subjectAltName"])
    assert sans =~ "DNS:healer.example.com" and sans =~ "IP Address:10.0.0.5"
    assert sans =~ "URI:spiffe://heals.dev/healer"

    assert openssl([
             "x509",
             "-in",
             Path.join(out, "probes/patient-checkout.crt"),
             "-noout",
             "-ext",
             "subjectAltName"
           ]) =~
             "URI:spiffe://heals.dev/patient/checkout"

    assert openssl([
             "x509",
             "-in",
             Path.join(out, "probes/probe-k8s.crt"),
             "-noout",
             "-ext",
             "subjectAltName"
           ]) =~
             "URI:spiffe://heals.dev/probe/k8s"

    assert openssl(["x509", "-in", healer, "-noout", "-text"]) =~ "ecdsa-with-SHA384"
    assert File.read!(Path.join(out, "healer/tls/ca.crt")) == File.read!(ca)

    # The signing key: ML-DSA-87, a pair that signs and verifies.
    key = JSON.decode!(File.read!(Path.join(out, "healer/keys/healer.key.json")))
    pub = JSON.decode!(File.read!(Path.join(out, "probes/healer.pub.json")))
    assert key["algorithm"] == "ml-dsa-87" and key["key_id"] == "healer"
    assert Map.delete(key, "private") == pub
    sig = :crypto.sign(:mldsa87, :none, "step", Base.decode64!(key["private"]))
    assert :crypto.verify(:mldsa87, :none, "step", sig, Base.decode64!(pub["public"]))

    # The approver's token, stored as the healer derives it.
    token = String.trim(File.read!(Path.join(out, "tokens/approvers/alice.token")))
    [_, cred, secret] = Regex.run(~r/\Aheals_([0-9a-f]{24})_([A-Za-z0-9_-]{43})\z/, token)

    %{"version" => 1, "approvers" => [a]} =
      JSON.decode!(File.read!(Path.join(out, "healer/approvers.json")))

    assert a["id"] == "alice" and a["credential"] == cred and a["iterations"] == 210_000
    assert a["roles"] == ["checkout/*=approve", "*=deny"]

    assert :crypto.pbkdf2_hmac(:sha384, secret, Base.decode64!(a["salt"]), 210_000, 48) ==
             Base.decode64!(a["hash"])

    refute File.read!(Path.join(out, "healer/approvers.json")) =~ secret

    # The healer's environment.
    env = File.read!(Path.join(out, "healer.env"))
    intent = String.trim(File.read!(Path.join(out, "keys/intent_log.key")))
    am = String.trim(File.read!(Path.join(out, "tokens/ingest/alertmanager.token")))
    otel = String.trim(File.read!(Path.join(out, "tokens/ingest/otel.token")))
    assert byte_size(intent) == 64 and byte_size(am) == 64
    assert env =~ "HEALS_TLS_CERT=/etc/heals/tls/healer.crt\n"
    assert env =~ "HEALS_TLS_CA=/etc/heals/tls/ca.crt\n"
    assert env =~ "HEALS_SIGNING_KEY=/etc/heals/keys/healer.key.json\n"
    assert env =~ "HEALS_INTENT_LOG_KEY=#{intent}\n"
    assert env =~ "HEALS_APPROVERS_FILE=/etc/heals/approvers.json\n"
    assert env =~ "HEALS_INGEST_TOKENS=checkout,patient_zero=#{am};*=#{otel}\n"
    assert env =~ "HEALS_MULTI_PATIENT_PROBES=k8s:*\n"
    assert env =~ "HEALS_PROBE_LINK_IP=0.0.0.0\n"
    assert env =~ "DATABASE_URL=ecto://heals:pw@db:5432/heals\n"
    assert env =~ "HEALS_DB_CA=/etc/heals/db-ca.pem\n"

    operator = File.read!(Path.join(out, "operator.env"))
    assert operator =~ "HEALS_URL=https://healer.example.com:7490\n"
    assert operator =~ "HEALS_CA=#{ca}\n"
    assert operator =~ "HEALS_TOKEN_FILE=#{Path.join(out, "tokens/approvers/alice.token")}\n"
  end

  test "--plan --json says what it would write and writes nothing", %{out: out} do
    assert {:ok, json} = init(["--out", out, "--plan", "--json", "--patient", "patient_zero"])
    plan = JSON.decode!(json)
    refute File.exists?(out)
    assert plan["writes"] == false and plan["out"] == out
    files = Map.new(plan["files"], &{&1["path"], &1})

    assert files["ca/ca.key"] == %{
             "path" => "ca/ca.key",
             "action" => "create",
             "mode" => "0600",
             "secret" => true,
             "about" => files["ca/ca.key"]["about"]
           }

    assert files["probes/patient-patient_zero.crt"]["mode"] == "0644"
    assert files["tokens/approvers/admin.token"]["action"] == "create"
    assert "HEALS_INTENT_LOG_KEY" in plan["env"] and "DATABASE_URL" not in plan["env"]
    refute json =~ "BEGIN"

    # Once written: the same plan keeps what exists and updates what is derived.
    assert {:ok, _} =
             init([
               "--out",
               out,
               "--yes",
               "--patient",
               "patient_zero",
               "--database-url",
               "ecto://u:pw-xyz123@db/h"
             ])

    assert {:ok, json} = init(["--out", out, "--plan", "--json", "--patient", "checkout"])
    plan = JSON.decode!(json)
    files = Map.new(plan["files"], &{&1["path"], &1["action"]})
    assert files["ca/ca.key"] == "keep" and files["probes/patient-patient_zero.crt"] == "keep"
    assert files["probes/patient-checkout.crt"] == "create" and files["healer.env"] == "update"
    assert plan["manifest"]["database_url"] == "(set)"
    refute json =~ "pw-xyz123"

    assert {:ok, text} = init(["--out", out, "--plan"])
    assert text =~ "keep   ca/ca.crt"
  end

  test "run again, it adds what is asked and keeps the rest", %{out: out} do
    assert {:ok, _} = init(["--out", out, "--yes", "--sender", "a"])
    ca = File.read!(Path.join(out, "ca/ca.key"))
    healer = File.read!(Path.join(out, "healer/tls/healer.crt"))
    signing = File.read!(Path.join(out, "healer/keys/healer.key.json"))
    admin = File.read!(Path.join(out, "tokens/approvers/admin.token"))

    assert {:ok, json} =
             init([
               "--out",
               out,
               "--yes",
               "--json",
               "--patient",
               "p1",
               "--sender",
               "b:p1",
               "--approver",
               "bob"
             ])

    assert %{"writes" => true, "senders" => %{"a" => "ingest:" <> _, "b" => "ingest:" <> _}} =
             JSON.decode!(json)

    assert File.read!(Path.join(out, "ca/ca.key")) == ca
    assert File.read!(Path.join(out, "healer/tls/healer.crt")) == healer
    assert File.read!(Path.join(out, "healer/keys/healer.key.json")) == signing
    assert File.read!(Path.join(out, "tokens/approvers/admin.token")) == admin
    assert File.exists?(Path.join(out, "probes/patient-p1.crt"))

    ids =
      JSON.decode!(File.read!(Path.join(out, "healer/approvers.json")))["approvers"]
      |> Enum.map(& &1["id"])

    assert ids == ["admin", "bob"]

    assert File.read!(Path.join(out, "healer.env")) =~
             ~r/HEALS_INGEST_TOKENS=\*=[0-9a-f]{64};p1=[0-9a-f]{64}\n/
  end

  test "ML-DSA-87 certificates (OpenSSL 3.5 and later)", %{out: out} do
    assert {:ok, _} = init(["--out", out, "--yes", "--alg", "mldsa87", "--patient", "p"])
    text = openssl(["x509", "-in", Path.join(out, "healer/tls/healer.crt"), "-noout", "-text"])
    assert text =~ "ML-DSA-87"

    assert openssl([
             "verify",
             "-CAfile",
             Path.join(out, "ca/ca.crt"),
             Path.join(out, "probes/patient-p.crt")
           ]) =~ "OK"
  end

  test "asks on a terminal, shows the plan, and writes only when told to", %{out: out} do
    answers = fn list ->
      {:ok, agent} = Agent.start_link(fn -> list end)

      %{
        terminal?: true,
        ask: fn _prompt ->
          Agent.get_and_update(agent, fn
            [a | rest] -> {a, rest}
            [] -> {:eof, []}
          end)
        end
      }
    end

    # Names, patients, heal-k8s, senders, approvers, then the confirmation.
    capture_io(:stderr, fn ->
      assert {:error, "nothing written"} =
               init(["--out", out], answers.(["\n", "p1\n", "y\n", "", "", "n\n"]))
    end)

    refute File.exists?(out)

    assert {:error, "nothing written: no answer"} = init(["--out", out], answers.(["\n"]))

    capture_io(:stderr, fn ->
      assert {:ok, _} =
               init(
                 ["--out", out],
                 answers.(["h.example.com\n", "p1,p2\n", "yes\n", "am:p1\n", "carol\n", "y\n"])
               )
    end)

    m = JSON.decode!(File.read!(Path.join(out, "heals-init.json")))
    assert m["names"] == ["h.example.com"] and m["patients"] == ["p1", "p2"] and m["k8s"] == true
    assert m["senders"] == %{"am" => ["p1"]} and Map.keys(m["approvers"]) == ["carol"]
  end

  test "refuses what isn't valid, before writing anything", %{out: out} do
    for {argv, message} <- [
          {["--name", "bad name"], "is neither a DNS name nor an IP address"},
          {["--patient", "a/b"], "--patient \"a/b\""},
          {["--sender", "Bad"], "--sender \"Bad\""},
          {["--sender", "s:"], "--sender s: patients"},
          {["--approver", "heals"], "--approver \"heals\""},
          {["--approver", "a:*=root"], "--approver a: roles"},
          {["--alg", "rsa"], "--alg must be"},
          {["--listen", "anywhere"], "--listen must be an IP"},
          {["--days", "0"], "--days must be"},
          {["--ca-days", "99999"], "--ca-days must be"},
          {["--config-dir", "etc"], "--config-dir must be an absolute path"},
          {["--key-id", "a b"], "--key-id"}
        ] do
      assert {:error, text} = init(["--out", out, "--yes" | argv])
      assert text =~ message
    end

    refute File.exists?(out)
    assert {:error, "init takes no argument" <> _} = init(["extra"])
    assert {:error, "unknown option --nope" <> _} = init(["--nope"])
  end

  test "keeps a pair whole, its CA with its certificates, and its folders private", %{out: out} do
    assert {:ok, _} = init(["--out", out, "--yes", "--patient", "p"])

    File.rm!(Path.join(out, "probes/patient-p.key"))
    assert {:error, text} = init(["--out", out, "--yes"])
    assert text =~ "patient-p.crt and .key: only one of them exists"
    File.rm!(Path.join(out, "probes/patient-p.crt"))

    File.rm!(Path.join(out, "ca/ca.key"))
    File.rm!(Path.join(out, "ca/ca.crt"))
    assert {:error, text} = init(["--out", out, "--yes"])
    assert text =~ "holds certificates but no CA"

    File.write!(Path.join(out, "heals-init.json"), "{}")
    assert {:error, text} = init(["--out", out, "--yes"])
    assert text =~ "is not a heals init manifest"

    File.chmod!(out, 0o755)
    File.rm!(Path.join(out, "heals-init.json"))
    File.rm_rf!(Path.join(out, "probes"))
    File.rm_rf!(Path.join(out, "healer"))
    assert {:error, text} = init(["--out", out, "--yes"])
    assert text =~ "can be read by others: chmod 700 it"
  end

  test "an unreadable token or manifest is an error, not a crash", %{out: out} do
    assert {:ok, _} = init(["--out", out, "--yes", "--sender", "s"])
    File.write!(Path.join(out, "tokens/approvers/admin.token"), "not a token")
    assert {:error, text} = init(["--out", out, "--yes"])
    assert text =~ "admin.token is not a heals personal token"

    File.rm!(Path.join(out, "tokens/ingest/s.token"))
    File.mkdir!(Path.join(out, "tokens/ingest/s.token"))
    File.rm!(Path.join(out, "tokens/approvers/admin.token"))
    assert {:error, text} = init(["--out", out, "--yes"])
    assert text =~ "can't read"

    File.rm!(Path.join(out, "heals-init.json"))
    File.mkdir!(Path.join(out, "heals-init.json"))
    assert {:error, "can't read " <> _} = init(["--out", out, "--yes"])
  end

  test "openssl failing, or missing, is reported", %{out: out} do
    failing = Map.put(@deps, :openssl, fn args -> {"no such algorithm #{hd(args)}", 1} end)

    assert {:error, "openssl ecparam failed (1): no such algorithm ecparam"} =
             init(["--out", out, "--yes"], failing)

    missing = Map.put(@deps, :openssl, fn _ -> raise ErlangError, original: :enoent end)
    assert {:error, "can't run openssl: " <> _} = init(["--out", out <> "2", "--yes"], missing)

    # The leaf's request failing, after the CA.
    leaf =
      Map.put(@deps, :openssl, fn
        ["req", "-new" | _] -> {"bad request", 2}
        args -> System.cmd("openssl", args, stderr_to_stdout: true)
      end)

    assert {:error, "openssl req failed (2): bad request"} =
             init(["--out", out <> "3", "--yes"], leaf)

    refute File.exists?(Path.join(out <> "3", "healer/tls/healer.csr"))
  end
end
