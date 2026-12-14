defmodule Heals.DoctorTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Heals.CLI

  # One heals init folder for every test: a CA, the healer's certificate
  # (localhost, 127.0.0.1) and a patient's.
  setup_all do
    dir =
      Path.join(
        System.tmp_dir!(),
        "heals-doctor-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}"
      )

    {:ok, _} =
      CLI.run(
        [
          "init",
          "--out",
          dir,
          "--yes",
          "--patient",
          "p",
          "--name",
          "localhost",
          "--name",
          "127.0.0.1"
        ],
        %{},
        nil,
        %{terminal?: false}
      )

    on_exit(fn -> File.rm_rf!(dir) end)

    der = fn rel ->
      [{:Certificate, der, _}] = :public_key.pem_decode(File.read!(Path.join(dir, rel)))
      der
    end

    %{
      dir: dir,
      healer: der.("healer/tls/healer.crt"),
      patient: der.("probes/patient-p.crt"),
      env: %{
        "HEALS_URL" => "https://localhost:7490",
        "HEALS_CA" => Path.join(dir, "ca/ca.crt"),
        "HEALS_TOKEN_FILE" => Path.join(dir, "tokens/approvers/admin.token")
      }
    }
  end

  @whoami JSON.encode!(%{
            "id" => "admin",
            "roles" => [%{"scope" => "*", "role" => "approve"}],
            "kill_switch" => false
          })

  @report %{
    "database" => %{"ok" => true},
    "intent_log" => %{"ok" => true, "seq" => 7, "head" => String.duplicate("ab", 48)},
    "kill_switch" => false,
    "signing_key" => true,
    "probes" => [
      %{"patient" => "p", "kind" => "beam", "connected_at" => "t"},
      %{"patient" => "p", "kind" => "beam", "connected_at" => "t"}
    ],
    "policy" => %{
      "file" => "/etc/heals/policy.json",
      "sha256" => "0123456789abcdef" <> String.duplicate("0", 48),
      "signed_by" => "fedcba9876543210" <> String.duplicate("1", 48),
      "key_id" => "policy",
      "runbooks" => 3,
      "security_signals" => 1,
      "modes" => 2,
      "quiet_after_ms" => 45_000
    },
    "listeners" => %{
      "approvals_api" => %{"ip" => "0.0.0.0", "port" => 7490, "tls" => true},
      "probe_link" => %{"ip" => "127.0.0.1", "port" => 7443, "tls" => false}
    }
  }

  # A healer that answers everything well, with overrides: `answers`
  # (url => {status, body} or {:error, text}), `cmd` output for rpc
  # expressions, and the certificate it presents.
  defp deps(ctx, over) do
    me = self()

    answers =
      Map.merge(
        %{
          "https://localhost:7490/healthz" => {200, "ok"},
          "https://localhost:7490/v1/whoami" => {200, @whoami},
          "https://localhost:7480/healthz" => {200, "ok"}
        },
        over[:answers] || %{}
      )

    %{
      http: fn :get, url, headers, nil, opts ->
        send(me, {:http, url, headers, opts})

        case Map.fetch(answers, url) do
          {:ok, {:error, text}} -> {:error, text}
          {:ok, {status, body}} -> {:ok, status, body}
          :error -> {:error, "could not reach the healer: econnrefused"}
        end
      end,
      tls: over[:tls] || fn "localhost", 7490, _ssl -> {:ok, ctx.healer} end,
      cmd: fn program, args ->
        send(me, {:cmd, program, args})
        (over[:cmd] || (&rpc/1)).(List.last(args))
      end,
      now: over[:now] || fn -> System.os_time(:second) end
    }
  end

  # The healer's rpc answers, as Healer.Release prints them.
  defp rpc("Healer.Release.doctor()"), do: {"noise\n" <> JSON.encode!(@report) <> "\n", 0}

  defp rpc(_smoke),
    do:
      {JSON.encode!(%{
         "ok" => true,
         "patient" => "patient_zero",
         "state" => "kept",
         "stages" => [
           %{"stage" => "signal", "ms" => 0},
           %{"stage" => "applied", "ms" => 61},
           %{"stage" => "kept", "ms" => 30_512}
         ]
       }), 0}

  defp doctor(ctx, argv, over \\ %{}, env \\ nil),
    do: CLI.run(["doctor" | argv], env || ctx.env, nil, deps(ctx, over))

  defp lines(text),
    do: text |> String.split("\n") |> Map.new(&{String.slice(&1, 6, 13) |> String.trim(), &1})

  test "a healthy healer: every check through the API passes; the rest is skipped, saying why",
       ctx do
    assert {:ok, text} = doctor(ctx, [])
    l = lines(text)
    assert l["approvals API"] =~ "pass  approvals API https://localhost:7490 answers"

    assert l["certificate"] =~
             ~r/pass .* verifies, names spiffe:\/\/heals.dev\/healer; expires \d{4}-\d\d-\d\d \(36[45] days\)/

    assert l["token"] =~ "pass  token         signs in as admin (*=approve)"

    assert l["database"] =~
             "pass  database      answers (the healer read the token's credential from it)"

    assert l["kill switch"] =~ "pass  kill switch   off"
    assert l["ingest"] =~ "pass  ingest        https://localhost:7480 answers"
    assert l["intent log"] =~ "skip  intent log    not on the approvals API: pass --rpc"
    assert l["probes"] =~ "skip"
    assert l["policy"] =~ "skip  policy        not on the approvals API: pass --rpc"

    token = String.trim(File.read!(ctx.env["HEALS_TOKEN_FILE"]))

    assert_received {:http, "https://localhost:7490/v1/whoami",
                     [{"authorization", "Bearer " <> ^token} | _], [ca: _]}
  end

  test "with --rpc and --smoke it asks the healer itself", ctx do
    assert {:ok, text} =
             doctor(ctx, [
               "--rpc",
               "docker exec heals-healer /app/bin/healer rpc",
               "--smoke",
               "--ingest-url",
               "https://localhost:7480/"
             ])

    assert_received {:cmd, "docker",
                     ["exec", "heals-healer", "/app/bin/healer", "rpc", "Healer.Release.doctor()"]}

    assert_received {:cmd, "docker",
                     [_, _, _, "rpc", "Healer.Release.smoke_heal(\"patient_zero\")"]}

    l = lines(text)
    assert l["database"] =~ "pass  database      answers (asked inside the healer)"
    assert length(String.split(text, "database")) == 2
    assert l["intent log"] =~ "pass  intent log    the chain verifies; head seq=7 hash=abab"
    assert l["signing key"] =~ "pass  signing key   loaded"
    assert l["probes"] =~ "pass  probes        2 linked: p (beam)"

    assert l["policy"] ==
             "pass  policy        /etc/heals/policy.json sha256:0123456789ab signed by fedcba9876543210: 3 runbooks, 1 security rule, 2 modes, quiet after 45.0 s"

    assert l["listeners"] =~
             "pass  listeners     approvals_api 0.0.0.0:7490 tls, probe_link 127.0.0.1:7443 plaintext"

    assert l["smoke"] =~
             "pass  smoke         patient_zero: a no-op heal, kept; signal 0 ms, applied 61 ms, kept 30.5 s"
  end

  test "what the healer reports as wrong fails, and the exit is non-zero", ctx do
    report = %{
      "database" => %{"ok" => false, "error" => "connection refused"},
      "intent_log" => %{"ok" => false, "error" => "{:broken_at, 3}"},
      "signing_key" => false,
      "probes" => [],
      "listeners" => %{"http_ingest" => %{"ip" => "0.0.0.0", "port" => 7480, "tls" => false}}
    }

    cmd = fn
      "Healer.Release.doctor()" ->
        {JSON.encode!(report), 0}

      _ ->
        {JSON.encode!(%{
           "ok" => false,
           "state" => "rolled_back",
           "reason" => "not healthy",
           "stages" => [
             %{"stage" => "signal", "ms" => 0},
             %{"stage" => "rolled_back", "ms" => "x"}
           ]
         }), 0}
    end

    assert {:error, text} =
             doctor(ctx, ["--rpc", "bin/healer rpc", "--smoke", "--patient", "checkout"], %{
               cmd: cmd
             })

    l = lines(text)
    assert l["database"] =~ "fail  database      doesn't answer: \"connection refused\""
    assert l["intent log"] =~ "fail  intent log    the chain doesn't verify: \"{:broken_at, 3}\""
    assert l["signing key"] =~ "fail  signing key   none"
    assert l["probes"] =~ "warn  probes        none linked"
    assert l["policy"] =~ "skip  policy        this healer doesn't report its policy file"

    assert l["listeners"] =~
             "fail  listeners     http_ingest 0.0.0.0:7480 plaintext (plaintext off loopback)"

    assert l["smoke"] =~
             "fail  smoke         checkout: ended rolled_back: not healthy; signal 0 ms, rolled_back ?"
  end

  test "the policy line: none set, and keys the file leaves out", ctx do
    answer = fn policy ->
      %{
        cmd: fn
          "Healer.Release.doctor()" -> {JSON.encode!(Map.put(@report, "policy", policy)), 0}
          other -> rpc(other)
        end
      }
    end

    assert {:ok, text} = doctor(ctx, ["--rpc", "x"], answer.(nil))

    assert lines(text)["policy"] ==
             "skip  policy        no policy file (HEALS_POLICY_FILE unset): the image's compiled-in runbooks, rules and modes"

    partial = %{
      "file" => "/etc/heals/policy.json",
      "sha256" => "abcdef0123456789",
      "signed_by" => String.duplicate("a", 64),
      "modes" => 1
    }

    assert {:ok, text} = doctor(ctx, ["--rpc", "x"], answer.(partial))

    assert lines(text)["policy"] ==
             "pass  policy        /etc/heals/policy.json sha256:abcdef012345 signed by aaaaaaaaaaaaaaaa: 1 mode; compiled-in runbooks, security rules, quiet period"

    empty = %{"file" => "/p.json", "sha256" => "ab"}
    assert {:ok, text} = doctor(ctx, ["--rpc", "x", "--json"], answer.(empty))

    assert %{"name" => "policy", "status" => "pass", "detail" => detail} =
             Enum.find(JSON.decode!(text)["checks"], &(&1["name"] == "policy"))

    assert detail ==
             "/p.json sha256:ab signed by ?: compiled-in runbooks, security rules, modes, quiet period"
  end

  test "rpc that fails, prints no JSON, or isn't given", ctx do
    assert {:error, text} =
             doctor(ctx, ["--rpc", "bin/healer rpc"], %{
               cmd: fn _ -> {"--rpc-eval : RPC failed with reason :noconnection", 1} end
             })

    assert lines(text)["rpc"] =~
             "fail  rpc           --rpc failed (1): --rpc-eval : RPC failed with reason :noconnection"

    assert {:error, text} =
             doctor(ctx, ["--rpc", "bin/healer rpc"], %{cmd: fn _ -> {"ok\n", 0} end})

    assert lines(text)["rpc"] =~ "the healer's rpc printed no JSON"

    assert {:error, text} = doctor(ctx, ["--rpc", ""])
    assert lines(text)["rpc"] =~ "--rpc is empty"

    assert {:ok, text} = doctor(ctx, ["--smoke"])
    assert lines(text)["smoke"] =~ "skip  smoke         needs --rpc"

    no_probe = fn
      "Healer.Release.doctor()" -> {JSON.encode!(@report), 0}
      _ -> {JSON.encode!(%{"ok" => false, "error" => "no probe of patient_zero is linked"}), 0}
    end

    assert {:ok, text} = doctor(ctx, ["--rpc", "x", "--smoke"], %{cmd: no_probe})
    assert lines(text)["smoke"] =~ "skip  smoke         patient_zero has no probe linked"

    refused = fn
      "Healer.Release.doctor()" ->
        {JSON.encode!(@report), 0}

      _ ->
        {JSON.encode!(%{"ok" => false, "error" => "a smoke heal of patient_zero ran 5 s ago"}), 0}
    end

    # The healer's one-per-interval rule: not run, a skip that says why.
    assert {:ok, text} = doctor(ctx, ["--rpc", "x", "--smoke"], %{cmd: refused})

    assert lines(text)["smoke"] =~
             "skip  smoke         not run: a smoke heal of patient_zero ran 5 s ago"

    failing = fn
      "Healer.Release.doctor()" -> {JSON.encode!(@report), 0}
      _ -> {"down", 2}
    end

    assert {:error, text} = doctor(ctx, ["--rpc", "x", "--smoke"], %{cmd: failing})
    assert lines(text)["smoke"] =~ "fail  smoke         --rpc failed (2): down"

    # A patient name goes into an Elixir expression: only a name.
    assert {:error, text} =
             doctor(ctx, ["--rpc", "x", "--smoke", "--patient", "a\") ; System.halt(\""])

    assert lines(text)["smoke"] =~ "is not a patient name"
  end

  test "the kill switch on is a warning, not a failure", ctx do
    whoami = JSON.encode!(%{"id" => "admin", "roles" => [], "kill_switch" => true})

    assert {:ok, text} =
             doctor(ctx, [], %{answers: %{"https://localhost:7490/v1/whoami" => {200, whoami}}})

    assert lines(text)["kill switch"] =~
             "warn  kill switch   ON: the healer acts on nothing until it is lifted"
  end

  test "a token refused, missing, or an answer that isn't JSON", ctx do
    assert {:error, text} =
             doctor(ctx, [], %{answers: %{"https://localhost:7490/v1/whoami" => {401, "{}"}}})

    l = lines(text)
    assert l["token"] =~ "fail  token         the approvals API answered 401"
    assert l["database"] =~ "skip  database      unknown: the token didn't sign in"
    assert l["kill switch"] =~ "skip"

    assert {:error, text} =
             doctor(ctx, [], %{answers: %{"https://localhost:7490/v1/whoami" => {200, "<html>"}}})

    assert lines(text)["token"] =~ "the approvals API's answer is not JSON"

    assert {:error, text} =
             doctor(ctx, [], %{
               answers: %{"https://localhost:7490/v1/whoami" => {:error, "timeout"}}
             })

    assert lines(text)["token"] =~ "fail  token         timeout"

    env = Map.delete(ctx.env, "HEALS_TOKEN_FILE")
    assert {:error, text} = doctor(ctx, [], %{}, env)
    assert lines(text)["token"] =~ "no token: set HEALS_TOKEN_FILE"

    assert {:ok, _} = doctor(ctx, [], %{}, env |> Map.put("HEALS_TOKEN", "heals_x"))

    assert {:error, text} = doctor(ctx, ["--token-file", Path.join(ctx.dir, "nope")], %{}, env)
    assert lines(text)["token"] =~ "no token"
  end

  test "the API or ingest not answering fails", ctx do
    assert {:error, text} =
             doctor(ctx, [], %{
               answers: %{
                 "https://localhost:7490/healthz" => {503, ""},
                 "https://localhost:7480/healthz" =>
                   {:error, "could not reach the healer: econnrefused"}
               }
             })

    l = lines(text)
    assert l["approvals API"] =~ "fail  approvals API https://localhost:7490/healthz answered 503"

    assert l["ingest"] =~
             "fail  ingest        https://localhost:7480: could not reach the healer: econnrefused"
  end

  test "the certificate: wrong identity, expiring, expired, unverified, or plain http", ctx do
    patient = fn "localhost", 7490, _ -> {:ok, ctx.patient} end
    assert {:error, text} = doctor(ctx, [], %{tls: patient})

    assert lines(text)["certificate"] =~
             "fail  certificate   chain and host name verify, but it doesn't name spiffe://heals.dev/healer"

    soon = fn -> System.os_time(:second) + 350 * 86_400 end
    assert {:ok, text} = doctor(ctx, [], %{now: soon})

    assert lines(text)["certificate"] =~
             ~r/warn  certificate   verifies, .*; renew soon: expires .* \(1[45] days\)/

    later = fn -> System.os_time(:second) + 400 * 86_400 end
    assert {:error, text} = doctor(ctx, [], %{now: later})
    assert lines(text)["certificate"] =~ "fail  certificate   expired: expires"

    bad = fn _, _, _ -> {:error, {:tls_alert, {:unknown_ca, ~c"unknown ca"}}} end
    assert {:error, text} = doctor(ctx, [], %{tls: bad})

    assert lines(text)["certificate"] =~
             "fail  certificate   TLS to localhost:7490 failed: {:tls_alert"

    assert {:error, text} = doctor(ctx, [], %{}, Map.delete(ctx.env, "HEALS_CA"))
    assert lines(text)["certificate"] =~ "https needs the healer's CA file"

    env = %{ctx.env | "HEALS_URL" => "http://127.0.0.1:7490"}

    answers = %{
      "http://127.0.0.1:7490/healthz" => {200, "ok"},
      "http://127.0.0.1:7490/v1/whoami" => {200, @whoami},
      "http://127.0.0.1:7480/healthz" => {200, "ok"}
    }

    assert {:ok, text} = doctor(ctx, [], %{answers: answers}, env)

    assert lines(text)["certificate"] =~
             "skip  certificate   plain http (loopback): no certificate to check"

    # An IPv6 host keeps its brackets in the ingest URL.
    env = %{ctx.env | "HEALS_URL" => "http://[::1]:7490"}
    doctor(ctx, [], %{answers: answers}, env)
    assert_received {:http, "http://[::1]:7480/healthz", _, _}
  end

  test "--json: the checks as JSON", ctx do
    assert {:ok, json} = doctor(ctx, ["--json"])
    assert %{"checks" => checks} = JSON.decode!(json)

    assert %{"name" => "token", "status" => "pass", "detail" => "signs in as admin (*=approve)"} in checks
  end

  test "argument errors", ctx do
    assert {:error, "doctor takes no argument \"now\"" <> _} = doctor(ctx, ["now"])
    assert {:error, "unknown option --nope" <> _} = doctor(ctx, ["--nope"])
  end

  test "the real TLS check: TLS 1.3, the pinned CA and the host name", ctx do
    {:ok, listen} =
      :ssl.listen(0,
        certfile: to_charlist(Path.join(ctx.dir, "healer/tls/healer.crt")),
        keyfile: to_charlist(Path.join(ctx.dir, "healer/tls/healer.key")),
        versions: [:"tlsv1.3"],
        reuseaddr: true
      )

    {:ok, {_, port}} = :ssl.sockname(listen)

    server =
      Task.async(fn ->
        for _ <- 1..2 do
          {:ok, s} = :ssl.transport_accept(listen)
          _ = :ssl.handshake(s, 5_000)
        end
      end)

    {:ok, ssl} = Heals.HTTP.ssl_opts("https://127.0.0.1:#{port}", Path.join(ctx.dir, "ca/ca.crt"))
    assert {:ok, der} = Heals.Doctor.peer_cert("127.0.0.1", port, ssl)
    assert der == ctx.healer

    # The patient's CA doesn't sign anything here: a CA that isn't the
    # healer's is refused.
    {:ok, other} =
      Heals.HTTP.ssl_opts("https://127.0.0.1:#{port}", Path.join(ctx.dir, "probes/patient-p.crt"))

    assert {:error, _} = Heals.Doctor.peer_cert("127.0.0.1", port, other)
    Task.await(server)
    :ssl.close(listen)
  end
end
