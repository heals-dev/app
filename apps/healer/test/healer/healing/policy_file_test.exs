defmodule Healer.Healing.PolicyFileTest do
  @moduledoc "The healing policy file (HEALS_POLICY_FILE): decoding, checks, merge, record."
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Healing.{IntentEntry, PolicyFile, PolicySignature, Runbooks, Security, Signer}
  alias HealProtocol.Keys

  @moduletag :capture_log

  @example %{
    "runbooks" => [
      %{
        "name" => "checkout/crash_loop_after_deploy",
        "patient" => "checkout",
        "kind" => "crash",
        "source" => "deployment/checkout",
        "executor" => "probe:k8s",
        "senders" => ["probe:k8s"],
        "reason" => "checkout is crash-looping: roll it back.",
        "steps" => [%{"remedy" => "rollback_rollout", "params" => %{"workload" => "{{source}}"}}]
      },
      %{
        "name" => "any/flush",
        "patient" => "*",
        "kind" => "crash",
        "executor" => "patient",
        "senders" => ["patient", "ingest", "ingest:collector"],
        "steps" => [%{"remedy" => "flush_cache"}]
      },
      %{
        "name" => "shop/slow",
        "patient" => "shop",
        "contract" => "latency",
        "steps" => [%{"remedy" => "open_circuit", "params" => %{}}]
      }
    ],
    "security_signals" => [
      %{"sender" => "ingest:falco"},
      %{"sender" => "ingest:alertmanager", "sources" => ["KyvernoPrivilegedContainer"]}
    ],
    "modes" => %{"checkout" => "autopilot"},
    "quiet_after_ms" => 45_000
  }

  setup do
    healing = Application.fetch_env!(:healer, :healing)
    triage = Application.fetch_env!(:healer, :triage)
    runbooks = Application.get_env(:healer, :runbooks)
    file = Application.get_env(:healer, :policy_file)
    pubkey = Application.get_env(:healer, :policy_pubkey)
    dir = Path.join(System.tmp_dir!(), "heals-policy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    # The operator's policy key, pinned; signed!/2 signs with it.
    pub = Path.join(dir, "policy.pub.json")
    key = new_key(pub)
    Process.put(:policy_key, key)
    Application.put_env(:healer, :policy_pubkey, pub)

    on_exit(fn ->
      Application.put_env(:healer, :healing, healing)
      Application.put_env(:healer, :triage, triage)
      Application.put_env(:healer, :runbooks, runbooks)

      if file,
        do: Application.put_env(:healer, :policy_file, file),
        else: Application.delete_env(:healer, :policy_file)

      if pubkey,
        do: Application.put_env(:healer, :policy_pubkey, pubkey),
        else: Application.delete_env(:healer, :policy_pubkey)

      :persistent_term.erase({PolicyFile, :loaded})
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, pub: pub, key: key}
  end

  # A policy key pair as heals init makes it: the public file at `pub`.
  defp new_key(pub) do
    {public, private} = :crypto.generate_key(:mldsa87, [])

    File.write!(
      pub,
      JSON.encode!(%{
        "key_id" => "policy",
        "algorithm" => "ml-dsa-87",
        "public" => Base.encode64(public)
      })
    )

    %{public: public, private: private, key_id: "policy"}
  end

  # A signature file as heals policy sign writes it.
  defp sig_of(body, key, message \\ &PolicySignature.message/1) do
    JSON.encode!(%{
      "format" => "heals-policy-signature-v1",
      "algorithm" => "ml-dsa-87",
      "key_id" => key.key_id,
      "key_sha256" => PolicySignature.fingerprint(key.public),
      "signature" => Base.encode64(:crypto.sign(:mldsa87, :none, message.(body), key.private))
    })
  end

  # Writes the policy and its signature by the test's policy key.
  defp signed!(path, body) do
    File.write!(path, body)
    File.write!(path <> ".sig", sig_of(body, Process.get(:policy_key)))
  end

  # The log at info level (the tests' is warning).
  defp info_log(fun) do
    level = Logger.level()
    Logger.configure(level: :info)

    try do
      ExUnit.CaptureLog.capture_log([level: :info], fun)
    after
      Logger.configure(level: level)
    end
  end

  defp parse(map), do: PolicyFile.parse(JSON.encode!(map))

  defp error(map) do
    assert {:error, why} = parse(map)
    why
  end

  defp runbook(extra \\ %{}),
    do:
      Map.merge(
        %{"name" => "r", "patient" => "p", "kind" => "crash", "steps" => [%{"remedy" => "x"}]},
        extra
      )

  describe "parse/1" do
    test "decodes the example to the compiled-in form" do
      assert {:ok, p} = parse(@example)

      assert p.sha256 ==
               Base.encode16(:crypto.hash(:sha256, JSON.encode!(@example)), case: :lower)

      assert [k8s, any, contract] = p.runbooks

      assert k8s == %{
               name: "checkout/crash_loop_after_deploy",
               patient: "checkout",
               kind: "crash",
               source: "deployment/checkout",
               executor: "probe:k8s",
               senders: ["probe:k8s"],
               reason: "checkout is crash-looping: roll it back.",
               steps: [%{remedy: "rollback_rollout", params: %{"workload" => "{{source}}"}}]
             }

      assert any.patient == :any
      assert any.executor == :patient
      assert any.senders == [:patient, :ingest, "ingest:collector"]
      assert any.steps == [%{remedy: "flush_cache", params: %{}}]

      assert contract == %{
               name: "shop/slow",
               patient: "shop",
               contract: "latency",
               steps: [%{remedy: "open_circuit", params: %{}}]
             }

      assert p.security_signals == [
               %{sender: "ingest:falco"},
               %{sender: "ingest:alertmanager", sources: ["KyvernoPrivilegedContainer"]}
             ]

      assert p.modes == %{"checkout" => :autopilot}
      assert p.quiet_after_ms == 45_000
    end

    test "every key is optional; {} keeps everything compiled in" do
      assert {:ok, p} = parse(%{})
      assert %{runbooks: nil, security_signals: nil, modes: nil, quiet_after_ms: nil} = p

      assert {:ok, %{runbooks: [], security_signals: [], modes: %{}}} =
               parse(%{"runbooks" => [], "security_signals" => [], "modes" => %{}})
    end

    test "what isn't JSON, or not as heals reads it" do
      assert {:error, "not JSON"} = PolicyFile.parse("{")
      assert {:error, "not JSON"} = PolicyFile.parse(~s({} x))
      assert {:error, "not UTF-8"} = PolicyFile.parse(<<"{\"a\":\"", 0xFF, "\"}">>)
      assert {:error, "must be a JSON object"} = PolicyFile.parse("[]")
      assert {:error, why} = PolicyFile.parse(~s({"modes": {}, "modes": {"a": "assist"}}))
      assert why =~ "a key twice"
      deep = String.duplicate("[", 40) <> String.duplicate("]", 40)
      assert {:error, why} = PolicyFile.parse(~s({"runbooks": #{deep}}))
      assert why =~ "nested deeper"
    end

    test "unknown keys are errors, at every level, by path" do
      assert error(%{"runbook" => []}) =~ ~r/^runbook: unknown key/

      assert error(%{"runbooks" => [runbook(), runbook(%{"name" => "s", "exector" => "probe"})]}) =~
               ~r/^runbooks\[1\]\.exector: unknown key/

      assert error(%{"runbooks" => [runbook(%{"state" => "auto"})]}) =~
               "runbooks[0].state: unknown key"

      assert error(%{"runbooks" => [runbook(%{"exact" => true})]}) =~
               "runbooks[0].exact: unknown key"

      assert error(%{"runbooks" => [runbook(%{"steps" => [%{"remedy" => "x", "level" => 1}]})]}) =~
               "runbooks[0].steps[0].level: unknown key"

      assert error(%{"security_signals" => [%{"sender" => "ingest:a", "source" => ["x"]}]}) =~
               "security_signals[0].source: unknown key"

      assert error(%{"runbooks" => [runbook(%{"Odd Key" => 1})]}) =~
               ~s(runbooks[0]["Odd Key"]: unknown key)
    end

    test "executor and senders map through a whitelist" do
      for {v, want} <- [
            {"patient", :patient},
            {"probe", :probe},
            {"probe:k8s", "probe:k8s"},
            {"patient:shop", "patient:shop"}
          ] do
        assert {:ok, %{runbooks: [rb]}} = parse(%{"runbooks" => [runbook(%{"executor" => v})]})
        assert rb.executor == want
      end

      for bad <- [
            "ingest",
            "ingest:x",
            "probe:",
            "Probe",
            "operator:smoke",
            "loopback:p",
            "",
            1,
            nil,
            ["probe"]
          ] do
        assert error(%{"runbooks" => [runbook(%{"executor" => bad})]}) =~
                 ~r/^runbooks\[0\]\.executor: must be "patient", "probe"/
      end

      for bad <- ["healer:contract", "operator:smoke", "probe:", "x", 3] do
        assert error(%{"runbooks" => [runbook(%{"senders" => ["probe", bad]})]}) =~
                 "runbooks[0].senders[1]: must be"
      end

      assert error(%{"runbooks" => [runbook(%{"senders" => []})]}) =~
               "runbooks[0].senders: must be a list"

      assert error(%{"runbooks" => [runbook(%{"senders" => List.duplicate("probe", 17)})]}) =~
               "runbooks[0].senders"
    end

    test "runbook fields: required, typed, bounded" do
      at = fn rb -> error(%{"runbooks" => [rb]}) end

      assert at.(Map.delete(runbook(), "name")) =~ "runbooks[0].name: required"

      assert at.(runbook(%{"name" => "heals/smoke"})) =~
               "runbooks[0].name: heals/smoke is the built-in"

      assert at.(runbook(%{"name" => String.duplicate("n", 256)})) =~ "runbooks[0].name"
      assert at.(runbook(%{"name" => "a\nb"})) =~ "runbooks[0].name"
      assert at.(Map.delete(runbook(), "patient")) =~ "runbooks[0].patient: required"
      assert at.(Map.delete(runbook(), "kind")) =~ "runbooks[0]: needs kind (or contract)"
      assert at.(runbook(%{"kind" => 1})) =~ "runbooks[0].kind: must be a string"
      assert at.(runbook(%{"source" => ""})) =~ "runbooks[0].source"
      assert at.(runbook(%{"namespace" => String.duplicate("n", 254)})) =~ "runbooks[0].namespace"
      assert at.(runbook(%{"contract" => "c"})) =~ "runbooks[0]: contract runbooks take no kind"
      assert at.(runbook(%{"steps" => []})) =~ "runbooks[0].steps: required"

      assert at.(runbook(%{"steps" => List.duplicate(%{"remedy" => "x"}, 9)})) =~
               "runbooks[0].steps"

      assert at.(runbook(%{"steps" => ["x"]})) =~ "runbooks[0].steps[0]: must be an object"
      assert at.(runbook(%{"steps" => [%{}]})) =~ "runbooks[0].steps[0].remedy: required"

      assert at.(runbook(%{"steps" => [%{"remedy" => String.duplicate("r", 65)}]})) =~
               "steps[0].remedy"

      assert at.(runbook(%{"steps" => [%{"remedy" => "x", "params" => []}]})) =~
               "steps[0].params: must be an object"

      assert error(%{"runbooks" => %{}}) == "runbooks: must be a list"
      assert error(%{"runbooks" => ["x"]}) == "runbooks[0]: must be an object"
    end

    test "params: at most 4096 bytes of JSON, known placeholders only" do
      big = %{"v" => String.duplicate("x", 4_100)}

      assert error(%{
               "runbooks" => [runbook(%{"steps" => [%{"remedy" => "x", "params" => big}]})]
             }) =~
               "runbooks[0].steps[0].params: more than 4096 bytes"

      bad = %{"a" => %{"b" => ["ok", "{{sorce}}"]}}

      assert error(%{
               "runbooks" => [runbook(%{"steps" => [%{"remedy" => "x", "params" => bad}]})]
             }) =~
               "runbooks[0].steps[0].params.a.b[1]: a placeholder other than"

      ok = %{"w" => "{{patient}}/{{kind}}/{{source}}/{{subject}}/{{namespace}}", "n" => 1}

      assert {:ok, _} =
               parse(%{
                 "runbooks" => [runbook(%{"steps" => [%{"remedy" => "x", "params" => ok}]})]
               })
    end

    test "names are unique in the file" do
      assert error(%{"runbooks" => [runbook(), runbook(%{"name" => "s"}), runbook()]}) ==
               "runbooks[2].name: the same name as runbooks[0]"
    end

    test "the compiled-in start check runs on each runbook: a contract runbook with a namespace" do
      rb = %{
        "name" => "c",
        "patient" => "p",
        "contract" => "latency",
        "steps" => [%{"remedy" => "x"}]
      }

      assert {:ok, _} = parse(%{"runbooks" => [rb]})

      assert error(%{"runbooks" => [runbook(), Map.put(rb, "namespace", "shop")]}) =~
               "runbooks[1]: a contract runbook can't name a namespace"

      with_param =
        Map.put(rb, "steps", [%{"remedy" => "x", "params" => %{"namespace" => "shop"}}])

      assert error(%{"runbooks" => [with_param]}) =~ "runbooks[0]: a contract runbook"
    end

    test "security rules: Security.check_rule/1, by path" do
      at = fn r -> error(%{"security_signals" => [%{"sender" => "ingest:ok"}, r]}) end
      assert at.(%{}) =~ "security_signals[1]: must be a rule with a sender"

      assert at.(%{"sender" => "falco"}) =~
               "security_signals[1].sender: must be an exact principal"

      assert at.(%{"sender" => "ingest:a", "sources" => []}) =~
               "security_signals[1].sources: must be a list"

      assert at.(%{"sender" => "ingest:a", "kinds" => [""]}) =~ "security_signals[1].kinds"
      assert at.("x") =~ "security_signals[1]: must be an object"

      assert error(%{"security_signals" => List.duplicate(%{"sender" => "a:b"}, 65)}) =~
               "at most 64"

      assert error(%{"security_signals" => %{}}) == "security_signals: must be a list"
    end

    test "modes: patient names to the three modes" do
      assert error(%{"modes" => %{"shop" => "auto"}}) ==
               ~s(modes.shop: must be observe, assist or autopilot)

      assert error(%{"modes" => %{"shop/a" => 1}}) ==
               ~s(modes["shop/a"]: must be observe, assist or autopilot)

      assert error(%{"modes" => %{"*" => "assist"}}) =~
               ~s(modes["*"]: the key must be a patient name)

      assert error(%{"modes" => []}) =~ "modes: must be an object"

      assert {:ok, %{modes: %{"a" => :observe, "b" => :assist}}} =
               parse(%{"modes" => %{"a" => "observe", "b" => "assist"}})
    end

    test "quiet_after_ms: a whole number of milliseconds in bounds" do
      for bad <- [999, 86_400_001, 1.5e4, "45000", nil] do
        assert error(%{"quiet_after_ms" => bad}) =~ "quiet_after_ms: must be a whole number"
      end
    end

    test "no error message holds a value from the file" do
      secret = "SECRET-#{System.unique_integer([:positive])}"

      for bad <- [
            %{"runbooks" => [runbook(%{"executor" => secret})]},
            %{"runbooks" => [runbook(%{"senders" => [secret]})]},
            %{
              "runbooks" => [
                runbook(%{"steps" => [%{"remedy" => "x", "params" => %{"k" => "{{#{secret}}}"}}]})
              ]
            },
            %{"security_signals" => [%{"sender" => secret}]},
            %{"modes" => %{"shop" => secret}},
            %{"quiet_after_ms" => secret},
            %{
              "runbooks" => [
                %{
                  "name" => secret,
                  "patient" => "p",
                  "contract" => "c",
                  "namespace" => "n",
                  "steps" => [%{"remedy" => "x"}]
                }
              ]
            },
            %{"runbooks" => [runbook(%{"name" => secret}), runbook(%{"name" => secret})]}
          ] do
        assert {:error, why} = parse(bad)
        refute why =~ secret
      end
    end
  end

  describe "read/1" do
    test "reads a regular file, or a link to one", %{dir: dir, pub: pub} do
      path = Path.join(dir, "policy.json")
      signed!(path, JSON.encode!(@example))
      assert {:ok, %{runbooks: [_, _, _]}} = PolicyFile.read(path, pub)

      link = Path.join(dir, "link.json")
      File.ln_s!(path, link)
      File.ln_s!(path <> ".sig", link <> ".sig")
      assert {:ok, _} = PolicyFile.read(link, pub)
    end

    test "refuses what isn't a regular file, a missing one, and one over 1 MiB", %{
      dir: dir,
      pub: pub
    } do
      assert {:error, "not a regular file (directory)"} = PolicyFile.read(dir, pub)

      assert {:error, "no such file or directory"} =
               PolicyFile.read(Path.join(dir, "none.json"), pub)

      big = Path.join(dir, "big.json")
      signed!(big, ~s({"modes":{}}) <> String.duplicate(" ", PolicyFile.max_file_bytes()))
      assert {:error, "larger than 1048576 bytes"} = PolicyFile.read(big, pub)
    end
  end

  describe "load/0 and apply/1: merge" do
    test "the file's keys replace the compiled-in ones; the built-in smoke runbook stays first",
         %{dir: dir} do
      path = Path.join(dir, "policy.json")
      signed!(path, JSON.encode!(@example))
      Application.put_env(:healer, :policy_file, path)
      compiled_mode = Application.fetch_env!(:healer, :healing)[:mode]

      log = info_log(fn -> assert :ok = PolicyFile.load() end)
      assert log =~ "policy file #{path} (sha256 "
      assert log =~ "3 runbooks, 2 security rules, 1 modes, quiet after 45000 ms"

      assert Enum.map(Application.get_env(:healer, :runbooks), & &1.name) ==
               ["checkout/crash_loop_after_deploy", "any/flush", "shop/slow"]

      assert ["heals/smoke" | rest] = Enum.map(Runbooks.all(), & &1.name)
      assert Enum.take(rest, 3) == ["checkout/crash_loop_after_deploy", "any/flush", "shop/slow"]
      refute "patient_zero/orders_gave_up" in rest
      assert :ok = Runbooks.check()
      assert :ok = Security.check()

      assert Enum.map(Security.rules(), & &1.sender) |> Enum.take(2) == [
               "ingest:falco",
               "ingest:alertmanager"
             ]

      healing = Application.fetch_env!(:healer, :healing)
      assert healing[:modes] == %{"checkout" => :autopilot}
      assert healing[:mode] == compiled_mode
      assert Application.fetch_env!(:healer, :triage)[:quiet_after_ms] == 45_000

      assert %{runbooks: 3, security_signals: 2, modes: 1, quiet_after_ms: 45_000} =
               PolicyFile.loaded()
    end

    test "keys the file leaves out keep their compiled-in values", %{dir: dir} do
      path = Path.join(dir, "policy.json")
      signed!(path, ~s({"modes": {"shop": "observe"}}))
      Application.put_env(:healer, :policy_file, path)
      runbooks = Application.get_env(:healer, :runbooks)
      quiet = Application.fetch_env!(:healer, :triage)[:quiet_after_ms]
      rules = Application.fetch_env!(:healer, :healing)[:security_signals]

      assert :ok = PolicyFile.load()
      assert Application.get_env(:healer, :runbooks) == runbooks
      assert Application.fetch_env!(:healer, :triage)[:quiet_after_ms] == quiet
      assert Application.fetch_env!(:healer, :healing)[:security_signals] == rules
      assert Application.fetch_env!(:healer, :healing)[:modes] == %{"shop" => :observe}

      assert %{runbooks: nil, security_signals: nil, modes: 1, quiet_after_ms: nil} =
               PolicyFile.loaded()
    end

    test "an empty runbooks list leaves only the smoke runbook and the database's", %{dir: dir} do
      path = Path.join(dir, "policy.json")
      signed!(path, ~s({"runbooks": []}))
      Application.put_env(:healer, :policy_file, path)
      assert :ok = PolicyFile.load()
      assert ["heals/smoke"] = Enum.map(Runbooks.all(), & &1.name)
    end

    test "a bad file raises, naming the file and the path, not the value", %{dir: dir} do
      path = Path.join(dir, "policy.json")

      signed!(
        path,
        JSON.encode!(%{
          "runbooks" => [runbook(), runbook(%{"name" => "b", "executor" => "SECRET"})]
        })
      )

      Application.put_env(:healer, :policy_file, path)
      runbooks = Application.get_env(:healer, :runbooks)

      e = assert_raise ArgumentError, fn -> PolicyFile.load() end
      assert e.message =~ "policy file #{path}: runbooks[1].executor: must be"
      refute e.message =~ "SECRET"
      assert Application.get_env(:healer, :runbooks) == runbooks
    end

    test "without a policy file: nothing loaded, nothing recorded" do
      Application.delete_env(:healer, :policy_file)
      assert :ok = PolicyFile.load()
      assert PolicyFile.loaded() == nil
      assert :ignore = PolicyFile.record()
      assert Repo.all(from e in IntentEntry, where: e.event == "policy_loaded") == []
    end
  end

  describe "record/0" do
    test "writes one policy_loaded entry: path, SHA-256, counts and runbook names only", %{
      dir: dir
    } do
      path = Path.join(dir, "policy.json")
      body = JSON.encode!(@example)
      signed!(path, body)
      Application.put_env(:healer, :policy_file, path)
      :ok = PolicyFile.load()

      assert :ignore = PolicyFile.record()
      [entry] = Repo.all(from e in IntentEntry, where: e.event == "policy_loaded")
      assert is_nil(entry.treatment_id)

      assert entry.data == %{
               "file" => path,
               "sha256" => Base.encode16(:crypto.hash(:sha256, body), case: :lower),
               "signed_by" => PolicySignature.fingerprint(Process.get(:policy_key).public),
               "key_id" => "policy",
               "runbooks" => 3,
               "security_signals" => 2,
               "modes" => 1,
               "runbook_names" => ["checkout/crash_loop_after_deploy", "any/flush", "shop/slow"]
             }

      assert PolicyFile.loaded().sha256 == entry.data["sha256"]
    end

    test "leaves out the counts of keys the file doesn't have", %{dir: dir} do
      path = Path.join(dir, "policy.json")
      signed!(path, ~s({"quiet_after_ms": 60000}))
      Application.put_env(:healer, :policy_file, path)
      :ok = PolicyFile.load()
      assert :ignore = PolicyFile.record()
      [entry] = Repo.all(from e in IntentEntry, where: e.event == "policy_loaded")
      assert Map.keys(entry.data) |> Enum.sort() == ["file", "key_id", "sha256", "signed_by"]
    end

    test "Release.doctor reports it for heals doctor (null without one)", %{dir: dir} do
      assert Healer.Release.doctor(fn _ -> :ok end)["policy"] == nil

      path = Path.join(dir, "policy.json")
      signed!(path, JSON.encode!(@example))
      Application.put_env(:healer, :policy_file, path)
      :ok = PolicyFile.load()

      assert Healer.Release.doctor(fn _ -> :ok end)["policy"] == %{
               "file" => path,
               "sha256" => PolicyFile.loaded().sha256,
               "signed_by" => PolicyFile.loaded().signed_by,
               "key_id" => "policy",
               "runbooks" => 3,
               "security_signals" => 2,
               "modes" => 1,
               "quiet_after_ms" => 45_000
             }
    end
  end

  describe "the rest of the edges" do
    test "an empty file, a policy_file that isn't a path, and a file that sets nothing", %{
      dir: dir,
      pub: pub
    } do
      empty = Path.join(dir, "empty.json")
      signed!(empty, "")
      assert {:error, "not JSON"} = PolicyFile.read(empty, pub)

      Application.put_env(:healer, :policy_file, 42)
      assert_raise ArgumentError, "policy_file must be a path", fn -> PolicyFile.load() end

      none = Path.join(dir, "none.json")
      signed!(none, "{}")
      Application.put_env(:healer, :policy_file, none)

      assert info_log(fn -> assert :ok = PolicyFile.load() end) =~
               "nothing set; compiled-in values kept"

      assert %{runbooks: nil, security_signals: nil, modes: nil, quiet_after_ms: nil} =
               PolicyFile.loaded()
    end

    test "more bounds, by path" do
      assert error(%{"runbooks" => [runbook(%{"patient" => 1})]}) =~
               "runbooks[0].patient: required"

      assert error(%{
               "runbooks" => [
                 %{
                   "name" => "c",
                   "patient" => "p",
                   "contract" => 7,
                   "steps" => [%{"remedy" => "x"}]
                 }
               ]
             }) =~ "runbooks[0].contract: must be a rule name"

      assert error(%{"runbooks" => List.duplicate(runbook(), 1_001)}) =~ "runbooks: at most 1000"

      modes = Map.new(1..10_001, &{"p#{&1}", "assist"})
      assert error(%{"modes" => modes}) =~ "modes: at most 10000"

      assert error(%{"runbooks" => [runbook(%{"reason" => String.duplicate("r", 256)})]}) =~
               "runbooks[0].reason"
    end
  end

  describe "signed" do
    setup %{dir: dir} do
      path = Path.join(dir, "policy.json")
      body = JSON.encode!(@example)
      signed!(path, body)
      Application.put_env(:healer, :policy_file, path)
      %{path: path, body: body}
    end

    defp load_error do
      e = assert_raise ArgumentError, fn -> PolicyFile.load() end
      e.message
    end

    test "a valid signature by the pinned key: loaded, signer recorded", %{path: path, pub: pub} do
      assert {:ok, p} = PolicyFile.read(path, pub)
      assert p.signed_by == PolicySignature.fingerprint(Process.get(:policy_key).public)
      assert p.key_id == "policy"
    end

    test "one changed byte doesn't verify", %{path: path, body: body} do
      File.write!(path, String.replace(body, "45000", "45001"))
      assert load_error() =~ "policy file #{path}: the signature doesn't verify"
      assert PolicyFile.loaded() == nil
    end

    test "a signature by another key", %{path: path, body: body, dir: dir} do
      other = new_key(Path.join(dir, "other.pub.json"))
      File.write!(path <> ".sig", sig_of(body, other))
      assert load_error() =~ "signed by another key"

      # Pinned the other key instead: the original signature is the stranger.
      signed!(path, body)
      Application.put_env(:healer, :policy_pubkey, Path.join(dir, "other.pub.json"))
      assert load_error() =~ "signed by another key"
    end

    test "the pinned key's fingerprint with another key_id", %{path: path, body: body} do
      key = Process.get(:policy_key)
      File.write!(path <> ".sig", sig_of(body, %{key | key_id: "other"}))
      assert load_error() =~ "key_id is not the pinned key's"
    end

    test "no signature, no public key, or a broken one", %{path: path, pub: pub, dir: dir} do
      File.rm!(path <> ".sig")
      assert load_error() =~ "#{path}.sig: no signature: sign the policy with heals policy sign"

      File.mkdir!(path <> ".sig")
      assert load_error() =~ "#{path}.sig: not a regular file"
      File.rmdir!(path <> ".sig")

      File.write!(path <> ".sig", String.duplicate(" ", 65_537))
      assert load_error() =~ "larger than 65536 bytes"

      for {bad, why} <- [
            {"nope", "not JSON"},
            {~s({"format": "x"}), "must hold exactly"},
            {JSON.encode!(%{
               "format" => "other",
               "algorithm" => "ml-dsa-87",
               "key_id" => "policy",
               "key_sha256" => "x",
               "signature" => "x"
             }), "is not heals-policy-signature-v1"},
            {JSON.encode!(%{
               "format" => "heals-policy-signature-v1",
               "algorithm" => "ed25519",
               "key_id" => "policy",
               "key_sha256" => "x",
               "signature" => "x"
             }), "must be ml-dsa-87"},
            {JSON.encode!(%{
               "format" => "heals-policy-signature-v1",
               "algorithm" => "ml-dsa-87",
               "key_id" => 1,
               "key_sha256" => "x",
               "signature" => "x"
             }), "values must be strings"}
          ] do
        File.write!(path <> ".sig", bad)
        assert load_error() =~ why
      end

      Application.delete_env(:healer, :policy_pubkey)
      assert load_error() =~ "HEALS_POLICY_PUBKEY is not set"

      Application.put_env(:healer, :policy_pubkey, Path.join(dir, "none.pub.json"))
      assert load_error() =~ "policy public key #{dir}/none.pub.json: no such file"

      File.write!(pub, "{}")
      Application.put_env(:healer, :policy_pubkey, pub)
      assert load_error() =~ "policy public key #{pub}: not a heals public key file"

      File.write!(
        pub,
        JSON.encode!(%{"key_id" => "p", "algorithm" => "ed25519", "public" => "AA=="})
      )

      assert load_error() =~ "must be ml-dsa-87"

      Application.put_env(:healer, :policy_pubkey, 7)
      assert load_error() =~ "policy_pubkey must be a path"
    end

    test "a step-style signature (no policy context) is refused", %{path: path, body: body} do
      File.write!(path <> ".sig", sig_of(body, Process.get(:policy_key), & &1))
      assert load_error() =~ "the signature doesn't verify"

      # Nor one that isn't base64, or isn't a signature at all.
      sig = JSON.decode!(File.read!(path <> ".sig"))
      File.write!(path <> ".sig", JSON.encode!(%{sig | "signature" => "!!"}))
      assert load_error() =~ "the signature doesn't verify"
      File.write!(path <> ".sig", JSON.encode!(%{sig | "signature" => "AAAA"}))
      assert load_error() =~ "the signature doesn't verify"
      assert PolicySignature.short("xyz") == "?"
      assert PolicySignature.short(String.duplicate("Z", 16)) == "?"
    end

    test "the healer's own step-signing key can't be the policy key", %{path: path, body: body} do
      key_file = Application.fetch_env!(:healer, :signing)[:key_file]
      own = Signer.public_file(key_file)
      {:ok, {_id, pair}} = Keys.read_private(key_file)

      Application.put_env(:healer, :policy_pubkey, own)

      File.write!(
        path <> ".sig",
        sig_of(body, %{public: pair.public, private: pair.private, key_id: "healer-test"})
      )

      assert load_error() =~ "is the healer's own step-signing key"
    end

    test "a signature written by heals policy sign verifies (the CLI's fixture)" do
      dir = Path.expand("../../fixtures/policy", __DIR__)
      Application.put_env(:healer, :policy_file, Path.join(dir, "policy.json"))
      Application.put_env(:healer, :policy_pubkey, Path.join(dir, "policy.pub.json"))
      assert :ok = PolicyFile.load()
      assert %{modes: 1, quiet_after_ms: 60_000, signed_by: fp} = PolicyFile.loaded()
      assert String.starts_with?(fp, "6ce85ebd8d9d5a31")
    end
  end
end
