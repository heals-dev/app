defmodule Heals.InitTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Heals.CLI

  # init never asks on these: no terminal.
  @deps %{terminal?: false}

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "heals-init-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}"
      )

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
               "/etc/heals/db-ca.pem",
               "--operator-url",
               "https://healer.example.com:7490"
             ])

    assert text =~ "create healer/tls/healer.crt"
    assert text =~ ~r/ingest sender alertmanager \(checkout,patient_zero\) is ingest:[0-9a-f]{12}/

    # No checkout of the repository: run in the Compose folder, which
    # resolves HEALS_DIR from itself.
    assert text =~
             "  HEALS_DIR=#{out} docker compose -f compose.yaml -f compose.operator.yaml up -d    # in the Compose folder: deploy/compose/README.md, 3. Start\n"

    refute text =~ "deploy/compose/compose.yaml"

    assert all_files(out) == [
             ".gitignore",
             "ca/ca.crt",
             "ca/ca.key",
             "ca/policy.key.json",
             "healer.env",
             "healer/approvers.json",
             "healer/keys/healer.key.json",
             "healer/policy.json",
             "healer/policy.json.sig",
             "healer/policy.pub.json",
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
    assert env =~ "HEALS_POLICY_FILE=/etc/heals/policy.json\n"
    assert env =~ "HEALS_POLICY_PUBKEY=/etc/heals/policy.pub.json\n"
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

    assert %{"action" => "create", "mode" => "0644", "secret" => false} =
             files["healer/policy.json"]

    assert "HEALS_POLICY_FILE" in plan["env"]
    assert "HEALS_INTENT_LOG_KEY" in plan["env"] and "DATABASE_URL" in plan["env"]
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
    assert files["healer/policy.json"] == "keep"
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

  test "run again with nothing new, it leaves the CA copies and approvers.json untouched",
       %{out: out} do
    args = ["--out", out, "--yes", "--patient", "p1", "--approver", "alice", "--approver", "bob"]
    assert {:ok, _} = init(args)

    kept = ~w(healer/tls/ca.crt probes/ca.crt healer/approvers.json healer.env operator.env)
    before = Map.new(kept, &{&1, File.stat!(Path.join(out, &1), time: :posix)})
    bytes = Map.new(kept, &{&1, File.read!(Path.join(out, &1))})
    # Make an mtime change visible, whatever the file system's resolution.
    for f <- kept, do: File.touch!(Path.join(out, f), before[f].mtime - 10)
    before = Map.new(kept, &{&1, File.stat!(Path.join(out, &1), time: :posix)})

    assert {:ok, _} = init(args)

    for f <- kept do
      after_ = File.stat!(Path.join(out, f), time: :posix)
      assert File.read!(Path.join(out, f)) == bytes[f], f
      assert {after_.inode, after_.mtime} == {before[f].inode, before[f].mtime}, f
    end

    # A real change is written: a new approver, and a changed role.
    assert {:ok, _} = init(args ++ ["--approver", "carol"])
    approvers = Path.join(out, "healer/approvers.json")
    assert File.stat!(approvers, time: :posix).inode != before["healer/approvers.json"].inode

    stored = JSON.decode!(File.read!(approvers))["approvers"]
    assert Enum.map(stored, & &1["id"]) == ["alice", "bob", "carol"]
    # The ones that were there keep their salt.
    old = JSON.decode!(bytes["healer/approvers.json"])["approvers"]
    assert Enum.take(stored, 2) == old

    # A token replaced by hand gets a fresh salt and hash.
    token = Path.join(out, "tokens/approvers/bob.token")
    File.write!(token, "heals_#{String.duplicate("a", 24)}_#{String.duplicate("b", 43)}\n")
    assert {:ok, _} = init(args)
    bob = Enum.find(JSON.decode!(File.read!(approvers))["approvers"], &(&1["id"] == "bob"))
    assert bob["credential"] == String.duplicate("a", 24)
    refute bob["salt"] == Enum.find(old, &(&1["id"] == "bob"))["salt"]
  end

  test "a moved folder: run again in its new place, operator.env names it, nothing else changes",
       %{out: out} do
    args = ["--yes", "--patient", "p1", "--approver", "alice", "--k8s-namespace", "heals"]
    assert {:ok, _} = init(["--out", out | args])
    moved = Path.join(Path.dirname(out), "elsewhere/heals")
    File.mkdir_p!(Path.dirname(moved))
    File.rename!(out, moved)
    files = all_files(moved) -- ["operator.env"]
    bytes = Map.new(files, &{&1, File.read!(Path.join(moved, &1))})

    assert {:ok, _} = init(["--out", moved, "--yes"])
    operator = File.read!(Path.join(moved, "operator.env"))
    assert operator =~ "HEALS_CA=#{Path.join(moved, "ca/ca.crt")}\n"
    assert operator =~ "HEALS_TOKEN_FILE=#{Path.join(moved, "tokens/approvers/alice.token")}\n"
    assert operator =~ "Moved or copied this folder? Run heals init"
    refute operator =~ out <> "/"
    assert all_files(moved) -- ["operator.env"] == files
    for f <- files, do: assert(File.read!(Path.join(moved, f)) == bytes[f], f)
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
    assert m["names"] == ["h.example.com", "localhost"]
    assert m["patients"] == ["p1", "p2"] and m["k8s"] == true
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
    File.rm!(Path.join(out, "ca/policy.key.json"))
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

  # Root reads and writes whatever the mode bits say: CI runs the tests in a
  # container as root (tools/ci-container.sh), where this can't be shown.
  @root match?({"0\n", 0}, System.cmd("id", ["-u"]))
  if @root, do: @tag(skip: "root ignores the mode bits")

  test "a folder it may not write (or read): one line that says so, and how to run it",
       %{out: out} do
    parent = Path.dirname(out)
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o500)
    on_exit(fn -> File.chmod(parent, 0o700) end)

    # Not there yet: the folder above, where it would be made, must be writable.
    assert {:error, text} = init(["--out", Path.join(out, "sub"), "--yes"])

    assert text ==
             "heals init can't read and write #{parent}: permission denied. " <>
               ~s{In the healer image, run the container as your own user: docker run --user "$(id -u):$(id -g)" ...}

    refute File.exists?(out)
    # --plan writes nothing: reading is enough.
    assert {:ok, _} = init(["--out", out, "--plan"])

    # There, but someone else's (the image's user on a folder made by root).
    File.chmod!(parent, 0o700)
    assert {:ok, _} = init(["--out", out, "--yes"])
    File.chmod!(out, 0o000)
    on_exit(fn -> File.chmod(out, 0o700) end)

    assert {:error, text} = init(["--out", out, "--yes"])
    assert text =~ "heals init can't read and write #{out}: permission denied."
    assert {:error, text} = init(["--out", out, "--plan"])
    assert text =~ "heals init can't read #{out}: permission denied."

    # A manifest it may not read says the same.
    File.chmod!(out, 0o700)
    File.chmod!(Path.join(out, "heals-init.json"), 0o000)

    assert {:error, text} = init(["--out", out, "--yes"])

    assert text =~
             "heals init can't read #{Path.join(out, "heals-init.json")}: permission denied."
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

  # The value of `key` in a manifest's data, base64-decoded.
  defp data(yaml, key) do
    [_, b64] = Regex.run(~r/^  #{Regex.escape(key)}: (\S+)$/m, yaml)
    Base.decode64!(b64)
  end

  test "the bundled database: a password of its own, in DATABASE_URL", %{out: out} do
    assert {:ok, json} = init(["--out", out, "--plan", "--json"])
    plan = JSON.decode!(json)
    assert plan["manifest"]["database"] == "bundled"

    assert %{"action" => "create", "mode" => "0600", "secret" => true} =
             Enum.find(plan["files"], &(&1["path"] == "db/password"))

    assert {:ok, _} = init(["--out", out, "--yes"])
    pw = String.trim(File.read!(Path.join(out, "db/password")))
    assert pw =~ ~r/\A[0-9a-f]{64}\z/
    assert mode(Path.join(out, "db/password")) == 0o600 and mode(Path.join(out, "db")) == 0o700
    env = File.read!(Path.join(out, "healer.env"))
    assert env =~ "\nDATABASE_URL=ecto://heals:#{pw}@127.0.0.1:5432/heals\n"
    refute env =~ "HEALS_DB_CA"
    # Without --sender, one "default" sender: no ingest off loopback without a token.
    assert env =~ ~r/\nHEALS_INGEST_TOKENS=\*=[0-9a-f]{64}\n/
    assert File.exists?(Path.join(out, "tokens/ingest/default.token"))

    # Kept on the next run; an external database replaces it in healer.env.
    assert {:ok, _} = init(["--out", out, "--yes"])
    assert String.trim(File.read!(Path.join(out, "db/password"))) == pw
    assert {:ok, _} = init(["--out", out, "--yes", "--database-url", "ecto://u:p@db/h"])
    assert File.read!(Path.join(out, "healer.env")) =~ "\nDATABASE_URL=ecto://u:p@db/h\n"

    assert {:error, "--bundled-db or --database-url/--db-ca, not both"} =
             init(["--out", out, "--yes", "--bundled-db", "--database-url", "ecto://u:p@db/h"])

    assert {:ok, _} = init(["--out", out, "--yes", "--bundled-db"])
    assert File.read!(Path.join(out, "healer.env")) =~ "@127.0.0.1:5432/heals\n"

    assert {:error, "--db-ca is for an external database" <> _} =
             init(["--out", out, "--yes", "--db-ca", "/ca.pem"])

    assert File.read!(Path.join(out, ".gitignore")) =~ "\n*\n"
  end

  test "--operator-url: heals doctor's address, and a name in the healer's certificate", %{
    out: out
  } do
    assert {:ok, _} = init(["--out", out, "--yes", "--name", "h.example.com"])
    assert File.read!(Path.join(out, "operator.env")) =~ "HEALS_URL=https://localhost:7490\n"

    sans =
      openssl([
        "x509",
        "-in",
        Path.join(out, "healer/tls/healer.crt"),
        "-noout",
        "-ext",
        "subjectAltName"
      ])

    assert sans =~ "DNS:h.example.com" and sans =~ "DNS:localhost"

    out2 = out <> "-2"

    assert {:ok, _} =
             init([
               "--out",
               out2,
               "--yes",
               "--name",
               "h.example.com",
               "--operator-url",
               "https://[::1]:17490/"
             ])

    assert File.read!(Path.join(out2, "operator.env")) =~ "HEALS_URL=https://[::1]:17490\n"

    sans =
      openssl([
        "x509",
        "-in",
        Path.join(out2, "healer/tls/healer.crt"),
        "-noout",
        "-ext",
        "subjectAltName"
      ])

    assert sans =~ "IP Address:0:0:0:0:0:0:0:1"

    for bad <- [
          "http://localhost:7490",
          "https://localhost:7490/api",
          "https://bad_host:1",
          "nope"
        ] do
      assert {:error, "--operator-url" <> _} =
               init(["--out", out, "--yes", "--operator-url", bad])
    end
  end

  test "--k8s-namespace: the chart's Secrets and ConfigMap, and the Service's names", %{out: out} do
    argv = ["--out", out, "--k8s-namespace", "heals", "--k8s", "--patient", "p", "--sender", "am"]
    assert {:ok, json} = init(argv ++ ["--plan", "--json"])
    plan = JSON.decode!(json)
    k8s = for %{"path" => "k8s/" <> f} = file <- plan["files"], do: {f, file["mode"]}

    assert k8s == [
             {"00-namespace.yaml", "0600"},
             {"heals-healer-tls.yaml", "0600"},
             {"heals-healer-keys.yaml", "0600"},
             {"heals-healer-env.yaml", "0600"},
             {"heals-healer-pub.yaml", "0600"},
             {"heals-healer-policy.yaml", "0600"},
             {"heals-k8s-tls.yaml", "0600"},
             {"heals-db.yaml", "0600"}
           ]

    assert "heals-healer.heals.svc" in plan["manifest"]["names"]
    refute File.exists?(out)

    assert {:ok, text} = init(argv ++ ["--yes"])
    assert text =~ "kubectl apply -f #{out}/k8s/"
    # The chart has no database default: init says which it chose.
    assert text =~ "    --set database.bundled.enabled=true\n"

    dir = Path.join(out, "k8s")
    assert mode(dir) == 0o700
    for f <- File.ls!(dir), do: assert(mode(Path.join(dir, f)) == 0o600)
    read = &File.read!(Path.join(dir, &1))

    assert read.("00-namespace.yaml") =~ "kind: Namespace\nmetadata:\n  name: heals\n"

    tls = read.("heals-healer-tls.yaml")
    assert tls =~ "kind: Secret\nmetadata:\n  name: heals-healer-tls\n  namespace: heals\n"
    assert tls =~ "type: kubernetes.io/tls\n"
    assert data(tls, "tls.crt") == File.read!(Path.join(out, "healer/tls/healer.crt"))
    assert data(tls, "tls.key") == File.read!(Path.join(out, "healer/tls/healer.key"))
    assert data(tls, "ca.crt") == File.read!(Path.join(out, "ca/ca.crt"))

    keys = read.("heals-healer-keys.yaml")

    assert data(keys, "healer.key.json") ==
             File.read!(Path.join(out, "healer/keys/healer.key.json"))

    assert data(keys, "approvers.json") == File.read!(Path.join(out, "healer/approvers.json"))

    env = read.("heals-healer-env.yaml")
    intent = String.trim(File.read!(Path.join(out, "keys/intent_log.key")))
    assert data(env, "HEALS_INTENT_LOG_KEY") == intent
    assert data(env, "DATABASE_URL") =~ "@127.0.0.1:5432/heals"
    refute env =~ "#"

    pub = read.("heals-healer-pub.yaml")
    assert pub =~ "kind: ConfigMap\nmetadata:\n  name: heals-healer-pub\n"
    [_, json] = Regex.run(~r/^  healer.pub.json: (.+)$/m, pub)
    assert JSON.decode!(json) == File.read!(Path.join(out, "probes/healer.pub.json"))

    policy = read.("heals-healer-policy.yaml")

    assert policy =~
             "kind: ConfigMap\nmetadata:\n  name: heals-healer-policy\n  namespace: heals\n"

    [_, json] = Regex.run(~r/^  policy.json: (.+)$/m, policy)
    assert JSON.decode!(json) == File.read!(Path.join(out, "healer/policy.json"))

    # The operator's edit of policy.json reaches the ConfigMap on the next run.
    edited = ~s({"modes": {"p": "observe"}}\n)
    File.write!(Path.join(out, "healer/policy.json"), edited)
    assert {:ok, _} = init(argv ++ ["--yes"])
    [_, json] = Regex.run(~r/^  policy.json: (.+)$/m, read.("heals-healer-policy.yaml"))
    assert JSON.decode!(json) == edited

    k8s_tls = read.("heals-k8s-tls.yaml")
    assert data(k8s_tls, "tls.crt") == File.read!(Path.join(out, "probes/probe-k8s.crt"))

    db = read.("heals-db.yaml")
    assert data(db, "password") == String.trim(File.read!(Path.join(out, "db/password")))

    sans =
      openssl([
        "x509",
        "-in",
        Path.join(out, "healer/tls/healer.crt"),
        "-noout",
        "-ext",
        "subjectAltName"
      ])

    assert sans =~ "DNS:heals-healer.heals.svc, DNS:heals-healer.heals.svc.cluster.local"

    # An external database with its CA: heals-db-ca instead of heals-db.
    ca = Path.join(out, "db-ca.pem")
    File.write!(ca, "-----BEGIN CERTIFICATE-----\nx\n-----END CERTIFICATE-----\n")

    assert {:ok, text} =
             init(["--out", out, "--yes", "--database-url", "ecto://u:p@db/h", "--db-ca", ca])

    assert text =~
             "    --set database.external.enabled=true --set database.external.caSecret=heals-db-ca\n"

    assert data(read.("heals-db-ca.yaml"), "ca.crt") == File.read!(ca)
    refute File.exists?(Path.join(dir, "heals-db.yaml"))

    File.rm!(ca)
    assert {:error, "can't read " <> _} = init(["--out", out, "--yes"])

    for {flag, bad} <- [{"--k8s-namespace", "Heals"}, {"--k8s-service", "a.b"}] do
      assert {:error, text} = init(["--out", out, "--yes", "--k8s-namespace", "x", flag, bad])
      assert text =~ flag
    end
  end

  test "--k8s-namespace's Next: a helm install that works: version, images, patients, namespaces",
       %{out: out} do
    vsn = Mix.Project.config()[:version]

    argv = [
      "--out",
      out,
      "--yes",
      "--k8s-namespace",
      "heals",
      "--k8s-patient",
      "checkout:shop",
      "--k8s-patient",
      "payments:pay,billing,heals"
    ]

    assert {:ok, text} = init(argv)

    assert text =~
             """
             Next:
               kubectl apply -f #{out}/k8s/
               kubectl create namespace billing
               kubectl create namespace pay
               kubectl create namespace shop
               # Images by tag: pin their digests instead (images.*.digest), deploy/helm/heals/README.md step 1
               helm install heals oci://docker.io/milsiz/heals-chart --version #{vsn} -n heals \\
                 --set images.healer.tag=v#{vsn} --set images.k8s.tag=v#{vsn} \\
                 --set-json 'healK8s.patients={"checkout":["shop"],"payments":["pay","billing","heals"]}' \\
                 --set healer.policy.configMap=heals-healer-policy \\
                 --set database.bundled.enabled=true
               kubectl -n heals exec -i heals-healer-0 -c healer -- \\
                 heals doctor --token-file /dev/stdin --url https://localhost:7490 --ca /etc/heals/tls/ca.crt \\
                 --rpc '/app/bin/healer rpc' < #{out}/tokens/approvers/admin.token
             """

    refute text =~ "operator.env; set +a; heals doctor"

    # The healer's own namespace comes from k8s/; heal-k8s gets its certificate.
    refute text =~ "kubectl create namespace heals"
    m = JSON.decode!(File.read!(Path.join(out, "heals-init.json")))
    assert m["k8s"] == true
    assert File.exists?(Path.join(out, "probes/probe-k8s.crt"))

    # Run again, the patients are kept and added to.
    assert {:ok, text} = init(["--out", out, "--yes", "--k8s-patient", "web:front"])

    assert text =~
             ~s('healK8s.patients={"checkout":["shop"],"payments":["pay","billing","heals"],"web":["front"]}')

    for bad <- ["checkout", "checkout:", "che ckout:shop", "checkout:Shop", "checkout:a_b"] do
      assert {:error, "--k8s-patient" <> _} = init(["--out", out, "--yes", "--k8s-patient", bad])
    end
  end

  test "--k8s-patient: a runbook to start from per patient, printed; the starter policy unchanged",
       %{out: out} do
    argv = [
      "--out",
      out,
      "--yes",
      "--k8s-patient",
      "checkout:shop",
      "--k8s-patient",
      "pay:pay,billing"
    ]

    assert {:ok, text} = init(argv)

    # A runbook's source is exact or matches everything (pod/<name> too):
    # nothing to write for "any deployment", so the policy keeps no runbooks.
    assert JSON.decode!(File.read!(Path.join(out, "healer/policy.json")))["runbooks"] == []
    assert text =~ "heal-k8s treats nothing yet: the starter policy has no runbooks"

    [_, block] = String.split(text, "with <deployment> filled in, then sign and load it:\n")
    [block | _] = String.split(block, "\n\n")

    filled =
      block
      |> String.replace("<deployment>", "web")
      |> String.replace("<pay or billing>", "billing")

    assert [checkout, pay] = JSON.decode!("[" <> filled <> "]")

    assert checkout == %{
             "name" => "checkout/web/crash_after_deploy",
             "patient" => "checkout",
             "kind" => "crash",
             "source" => "deployment/web",
             "executor" => "probe:k8s",
             "senders" => ["probe:k8s"],
             "reason" =>
               "web crash-loops after a deploy: return it to its last known-good revision.",
             "steps" => [
               %{"remedy" => "rollback_rollout", "params" => %{"workload" => "{{source}}"}}
             ]
           }

    # A patient in more than one namespace: the runbook names one, and the
    # step acts in the namespace the signal came from.
    assert pay["namespace"] == "billing"

    assert pay["steps"] == [
             %{
               "remedy" => "rollback_rollout",
               "params" => %{"workload" => "{{source}}", "namespace" => "{{namespace}}"}
             }
           ]

    # The same for agents, with --json.
    assert {:ok, json} = init(["--out", out, "--yes", "--json"])

    assert [%{"patient" => "checkout"}, %{"patient" => "pay"}] =
             JSON.decode!(json)["k8s_runbook_examples"]

    # Without heal-k8s patients, nothing is said.
    assert {:ok, text} = init(["--out", Path.join(Path.dirname(out), "other"), "--yes"])
    refute text =~ "heal-k8s treats nothing"
  end

  test "how to load an edited policy: Compose recreates, Kubernetes reloads", %{out: out} do
    assert {:ok, text} = init(["--out", out, "--yes"])
    assert text =~ "then recreate the healer (Compose: docker compose -f compose.yaml\n"
    assert text =~ "up -d --force-recreate healer). Compose mounts each file"
    refute text =~ "restartToken"

    assert {:ok, text} = init(["--out", out, "--yes", "--k8s-namespace", "heals"])
    assert text =~ "then update its ConfigMap (heals init --out #{out} --yes, then\n"
    assert text =~ "kubectl apply -f #{out}/k8s/heals-healer-policy.yaml), wait about a minute"
    assert text =~ "and run heals policy reload (the\n  policy_reload role;"
    refute text =~ "restartToken"
  end

  test "--k8s-namespace without --k8s-patient: says how to name heal-k8s's patients", %{out: out} do
    assert {:ok, text} = init(["--out", out, "--yes", "--k8s-namespace", "heals"])
    refute text =~ "kubectl create namespace"
    assert text =~ "  # heal-k8s's patients: heals init --k8s-patient <patient>:<namespace>\n"
    assert text =~ ~s(--set-json 'healK8s.patients={"<patient>":["<namespace>"]}' \\\n)
  end

  test "healer/policy.json: a valid empty starter, written once, never overwritten", %{out: out} do
    assert {:ok, text} = init(["--out", out, "--yes"])
    path = Path.join(out, "healer/policy.json")

    assert JSON.decode!(File.read!(path)) == %{
             "runbooks" => [],
             "security_signals" => [],
             "modes" => %{}
           }

    assert mode(path) == 0o644
    assert mode(Path.join(out, "healer")) == 0o700
    assert text =~ "create healer/policy.json"
    assert text =~ "healer/policy.json is the healing policy"
    assert text =~ "README.md: Policy file"

    edited = ~s({"quiet_after_ms": 45000}\n)
    File.write!(path, edited)
    assert {:ok, text} = init(["--out", out, "--yes", "--patient", "p"])
    assert text =~ "keep   healer/policy.json"
    assert File.read!(path) == edited
  end

  test "the policy key: made once, kept; the starter signed; an edited policy never re-signed",
       %{out: out} do
    assert {:ok, text} = init(["--out", out, "--yes"])
    key_path = Path.join(out, "ca/policy.key.json")
    pub_path = Path.join(out, "healer/policy.pub.json")
    policy = Path.join(out, "healer/policy.json")
    assert mode(key_path) == 0o600 and mode(pub_path) == 0o644
    assert mode(policy <> ".sig") == 0o644
    assert text =~ "healer/policy.json.sig: verifies."

    {:ok, key} = Heals.Policy.read_key(key_path, :private)
    {:ok, pub} = Heals.Policy.read_key(pub_path, :public)
    assert key.public == pub.public and key.key_id == "policy"
    assert :ok = Heals.Policy.check(File.read!(policy), File.read!(policy <> ".sig"), pub)

    # Run again: the key, the policy and its signature are kept.
    files = Map.new([key_path, pub_path, policy, policy <> ".sig"], &{&1, File.read!(&1)})
    assert {:ok, json} = init(["--out", out, "--yes", "--json", "--patient", "p"])
    assert Map.new(Map.keys(files), &{&1, File.read!(&1)}) == files
    assert JSON.decode!(json)["policy_signature"] == "verifies"

    # Edited and not signed: init says so, and doesn't sign it.
    File.write!(policy, ~s({"modes": {"p": "observe"}}\n))
    assert {:ok, plan} = init(["--out", out, "--plan"])
    assert plan =~ ~r/keep   healer\/policy.json.sig .*DOESN'T VERIFY/
    assert {:ok, text} = init(["--out", out, "--yes"])
    assert text =~ "WARNING: healer/policy.json.sig doesn't verify"
    assert text =~ "heals init never signs an edited policy"
    assert File.read!(policy <> ".sig") == files[policy <> ".sig"]
    assert {:ok, json} = init(["--out", out, "--yes", "--json"])
    assert JSON.decode!(json)["policy_signature"] == "invalid"

    # Signed by the operator: verifies again.
    assert {:ok, _} = CLI.run(["policy", "sign", "--key", key_path, policy], %{}, nil, @deps)
    assert {:ok, text} = init(["--out", out, "--yes"])
    assert text =~ "healer/policy.json.sig: verifies."

    # No signature at all.
    File.rm!(policy <> ".sig")
    assert {:ok, json} = init(["--out", out, "--plan", "--json"])
    sig = Enum.find(JSON.decode!(json)["files"], &(&1["path"] == "healer/policy.json.sig"))
    assert sig["action"] == "none" and sig["about"] =~ "MISSING"
    assert {:ok, text} = init(["--out", out, "--yes"])
    assert text =~ "WARNING: healer/policy.json.sig is missing"
    refute File.exists?(policy <> ".sig")

    # Half a key pair: the person decides.
    File.rm!(pub_path)
    assert {:error, text} = init(["--out", out, "--yes"])
    assert text =~ "policy.pub.json: only one of them exists"
  end

  test "the default admin may reload the policy; kill_switch and policy_reload are scope * only",
       %{out: out} do
    assert {:ok, _} = init(["--out", out, "--yes"])

    %{"approvers" => [admin]} =
      JSON.decode!(File.read!(Path.join(out, "healer/approvers.json")))

    assert "*=policy_reload" in admin["roles"] and "*=kill_switch" in admin["roles"]

    for bad <- ["ops:shop=policy_reload", "ops:shop=kill_switch"] do
      assert {:error, "--approver ops: roles are" <> _} =
               init(["--out", out, "--yes", "--approver", bad])
    end

    assert {:ok, _} = init(["--out", out, "--yes", "--approver", "ops:*=policy_reload"])
  end

  test "--k8s-namespace: the policy's signature in its ConfigMap, the key in heals-healer-keys",
       %{out: out} do
    assert {:ok, _} = init(["--out", out, "--yes", "--k8s-namespace", "heals"])
    dir = Path.join(out, "k8s")
    cm = File.read!(Path.join(dir, "heals-healer-policy.yaml"))
    [_, sig] = Regex.run(~r/^  policy.json.sig: (.+)$/m, cm)
    assert JSON.decode!(sig) == File.read!(Path.join(out, "healer/policy.json.sig"))

    keys = File.read!(Path.join(dir, "heals-healer-keys.yaml"))
    [_, pub] = Regex.run(~r/^  policy.pub.json: (.+)$/m, keys)
    assert Base.decode64!(pub) == File.read!(Path.join(out, "healer/policy.pub.json"))

    File.rm!(Path.join(out, "healer/policy.json.sig"))
    assert {:ok, _} = init(["--out", out, "--yes"])
    refute File.read!(Path.join(dir, "heals-healer-policy.yaml")) =~ "policy.json.sig"
  end
end
