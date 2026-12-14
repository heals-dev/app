defmodule Healer.Healing.UnitsTest do
  @moduledoc "The pure parts of healing: policy, runbooks; and the intent log and verdicts."
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Healing.{Health, IntentEntry, IntentLog, Policy, Runbooks}
  alias Healer.Incidents.Incident

  defp d(name, level, rev),
    do: {name, %{name: String.to_atom(name), level: level, reversibility: rev}}

  defp ctx(overrides \\ %{}) do
    Map.merge(
      %{
        mode: :assist,
        kill_switch?: false,
        signer_ready?: true,
        verdict: :degraded,
        frozen?: false,
        recent_for_patient: 0,
        recent_for_fingerprint: 0,
        limits: %{per_patient: 3, per_fingerprint: 2},
        descriptors:
          Map.new([
            d("restart", 1, :forward_only),
            d("quarantine", 2, :reversible),
            d("failover", 3, :reversible),
            d("rotate", 3, :forward_only),
            d("patch", 4, :reversible)
          ])
      },
      overrides
    )
  end

  defp steps(names), do: Enum.map(names, &%{remedy: &1, params: %{}})

  describe "policy" do
    test "the guards come first, in order" do
      s = steps(["quarantine"])

      assert {:deny, :no_signing_key} =
               Policy.decide(s, ctx(%{signer_ready?: false, verdict: :unknown}))

      assert {:deny, :verdict_unknown} = Policy.decide(s, ctx(%{verdict: :unknown}))
      assert {:deny, :verdict_healthy} = Policy.decide(s, ctx(%{verdict: :healthy}))

      # A security incident's workload usually looks healthy: no verdict
      # rule, the rest stays (and secure/2 makes a person approve it).
      assert {:auto, _} = Policy.decide(s, ctx(%{verdict: :healthy, security?: true}))

      assert {:deny, :frozen} =
               Policy.decide(s, ctx(%{verdict: :healthy, security?: true, frozen?: true}))

      assert {:deny, "remedy_not_offered:nope"} =
               Policy.decide(steps(["quarantine", "nope"]), ctx())

      assert {:deny, :frozen} = Policy.decide(s, ctx(%{frozen?: true}))
      assert {:deny, :budget} = Policy.decide(s, ctx(%{recent_for_patient: 3}))
      assert {:deny, :flapping} = Policy.decide(s, ctx(%{recent_for_fingerprint: 2}))
    end

    test "the autonomy table" do
      table = [
        {:observe, ["restart"], :auto},
        {:observe, ["quarantine"], :suggest},
        {:observe, ["patch"], :deny},
        {:assist, ["quarantine", "restart"], :auto},
        {:assist, ["failover"], :approve},
        {:assist, ["rotate"], :approve},
        {:assist, ["patch"], :approve},
        {:autopilot, ["failover"], :auto},
        {:autopilot, ["rotate"], :approve},
        {:autopilot, ["patch"], :approve}
      ]

      for {mode, names, want} <- table do
        assert {^want, _} = Policy.decide(steps(names), ctx(%{mode: mode})),
               "#{mode} #{inspect(names)}"
      end
    end

    test "on a plaintext link nothing runs on its own, not even level 1" do
      for names <- [["restart"], ["quarantine"], ["failover"]] do
        assert {:suggest, :plaintext_link} =
                 Policy.decide(steps(names), ctx(%{plaintext_link?: true, mode: :autopilot}))
      end

      assert {:deny, :budget} =
               Policy.decide(
                 steps(["restart"]),
                 ctx(%{plaintext_link?: true, recent_for_patient: 3})
               )
    end

    test "a security treatment past the budget waits for a person, with the budget as the reason" do
      over = %{security?: true, recent_for_patient: 3}

      for {mode, names} <- [{:assist, ["quarantine"]}, {:assist, ["failover"]}] do
        assert {:approve, :budget} = Policy.decide(steps(names), ctx(Map.put(over, :mode, mode)))
      end

      # What already waits for people, or is refused for another reason, stays.
      assert {:suggest, :observe_mode} =
               Policy.decide(steps(["quarantine"]), ctx(Map.put(over, :mode, :observe)))

      assert {:deny, :frozen} =
               Policy.decide(steps(["quarantine"]), ctx(Map.put(over, :frozen?, true)))

      assert {:deny, :flapping} =
               Policy.decide(
                 steps(["quarantine"]),
                 ctx(Map.put(over, :recent_for_fingerprint, 2))
               )

      # Under the budget a security treatment goes on to secure/2 as before.
      assert {:auto, _} = Policy.decide(steps(["quarantine"]), ctx(%{security?: true}))

      # At approval the budget doesn't hold it back; the rest still does.
      assert :ok = Policy.recheck(steps(["quarantine"]), ctx(over))

      assert {:deny, :kill_switch} =
               Policy.recheck(steps(["quarantine"]), ctx(Map.put(over, :kill_switch?, true)))
    end

    test "the kill switch drops a patient to observe" do
      assert {:suggest, _} =
               Policy.decide(steps(["quarantine"]), ctx(%{kill_switch?: true, mode: :autopilot}))
    end

    test "at approval, the kill switch, frozen and budgets are checked again" do
      assert :ok = Policy.recheck(steps(["quarantine"]), ctx())

      assert {:deny, :kill_switch} =
               Policy.recheck(steps(["quarantine"]), ctx(%{kill_switch?: true}))

      assert {:deny, :frozen} = Policy.recheck(steps(["quarantine"]), ctx(%{frozen?: true}))

      assert {:deny, :budget} =
               Policy.recheck(steps(["quarantine"]), ctx(%{recent_for_patient: 3}))
    end
  end

  describe "runbooks" do
    defp incident(attrs) do
      struct!(
        %Incident{
          patient: "pz",
          kind: "supervisor_gave_up",
          source: "Elixir.Orders.Sup",
          subject: nil
        },
        attrs
      )
    end

    test "the first match wins and params are filled from the incident" do
      rbs = [
        %{name: "other", patient: "someone", kind: "supervisor_gave_up", steps: []},
        %{
          name: "restart",
          patient: :any,
          kind: "supervisor_gave_up",
          steps: [
            %{
              remedy: "restart_child",
              params: %{"child" => "{{source}}", "who" => "{{patient}}/{{kind}}", n: 2}
            }
          ]
        }
      ]

      assert {:ok, %{name: "restart", steps: [%{remedy: "restart_child", params: params}]}} =
               Runbooks.match(incident(%{}), ["patient:pz"], rbs)

      assert params == %{
               "child" => "Elixir.Orders.Sup",
               "who" => "pz/supervisor_gave_up",
               "n" => 2
             }
    end

    test "params are filled in one pass, and a plan over the params bound is refused", %{
      patient: p
    } do
      # A sender's source and subject that hold placeholders themselves.
      source = String.duplicate("{{subject}}", 23)
      subject = String.duplicate("{{namespace}}", 19)
      ns = String.duplicate("n", 200)
      s = signal(p, %{source: source, subject: subject, data: %{"namespace" => ns}})
      {:ok, id} = Healer.Triage.ingest(s, "probe:k8s")
      i = Healer.Incidents.get(id)

      rb = fn params ->
        %{
          name: "rollback",
          patient: p,
          kind: "crash",
          executor: "probe:k8s",
          steps: [%{remedy: "rollback_rollout", params: params}]
        }
      end

      # Inserted values are never filled again.
      assert {:ok, %{steps: [%{params: %{"w" => ^source, "s" => ^subject}}]}} =
               Runbooks.match(i, ["probe:k8s"], [
                 rb.(%{"w" => "{{source}}", "s" => "{{subject}}"})
               ])

      assert {_, [%{params: %{"w" => ^source}}]} =
               Runbooks.plan_of(rb.(%{"w" => "{{source}}"}), i)

      # Filled params past 4096 bytes of JSON: the runbook proposes nothing.
      many = Map.new(1..20, &{"n#{&1}", "{{namespace}}"})
      assert :none = Runbooks.match(i, ["probe:k8s"], [rb.(many)])
      assert Runbooks.max_params_bytes() == 4_096
    end

    test "a namespace longer than any real one names nothing to act in", %{patient: p} do
      s =
        signal(p, %{source: "deployment/api", data: %{"namespace" => String.duplicate("n", 254)}})

      {:ok, id} = Healer.Triage.ingest(s, "probe:k8s")
      i = Healer.Incidents.get(id)

      rb = %{
        name: "rollback",
        patient: p,
        kind: "crash",
        executor: "probe:k8s",
        steps: [%{remedy: "rollback_rollout", params: %{"namespace" => "{{namespace}}"}}]
      }

      assert :none = Runbooks.match(i, ["probe:k8s"], [rb])
    end

    test "a symptom's namespace: matched, filled in, and never crossed", %{patient: p} do
      crash = fn ns ->
        s = signal(p, %{source: "deployment/api", data: %{"namespace" => ns}})
        {:ok, id} = Healer.Triage.ingest(s, "probe:k8s")
        Healer.Incidents.get(id)
      end

      rb = fn extra ->
        Map.merge(
          %{
            name: "rollback",
            patient: p,
            kind: "crash",
            executor: "probe:k8s",
            steps: [%{remedy: "rollback_rollout", params: %{"workload" => "{{source}}"}}]
          },
          extra
        )
      end

      i = crash.("shop-a")
      fixed_b = %{steps: [%{remedy: "rollback_rollout", params: %{"namespace" => "shop-b"}}]}

      # A step fixed on another namespace, or a runbook for another, doesn't match.
      assert :none = Runbooks.match(i, ["probe:k8s"], [rb.(fixed_b)])
      assert :none = Runbooks.match(i, ["probe:k8s"], [rb.(%{namespace: "shop-b"})])
      assert {:ok, _} = Runbooks.match(i, ["probe:k8s"], [rb.(%{namespace: "shop-a"})])

      templ = %{steps: [%{remedy: "rollback_rollout", params: %{"namespace" => "{{namespace}}"}}]}

      assert {:ok, %{namespace: "shop-a", steps: [%{params: %{"namespace" => "shop-a"}}]}} =
               Runbooks.match(i, ["probe:k8s"], [rb.(templ)])

      # The newest signal of the incident decides: now it comes from shop-b.
      _ = crash.("shop-b")
      assert {:ok, _} = Runbooks.match(i, ["probe:k8s"], [rb.(fixed_b)])
    end

    test "a sender the runbook leaves out can't hide its senders' namespace by flooding",
         %{patient: p} do
      s = signal(p, %{source: "deployment/api", data: %{"namespace" => "shop-a"}})
      {:ok, id} = Healer.Triage.ingest(s, "probe:k8s")

      for _ <- 1..25 do
        flood = signal(p, %{source: "deployment/api"})
        {:ok, ^id} = Healer.Triage.ingest(flood, "patient:" <> p)
      end

      i = Healer.Incidents.get(id)

      rb = fn params ->
        %{
          name: "rollback",
          patient: p,
          kind: "crash",
          executor: "probe:k8s",
          steps: [%{remedy: "rollback_rollout", params: params}]
        }
      end

      fixed_b = rb.(%{"namespace" => "shop-b"})
      templ = rb.(%{"namespace" => "{{namespace}}"})
      assert :none = Runbooks.match(i, ["probe:k8s"], [fixed_b])

      assert {:ok, %{steps: [%{params: %{"namespace" => "shop-a"}}]}} =
               Runbooks.match(i, ["probe:k8s"], [templ])

      assert {_, [%{params: %{"namespace" => "shop-a"}}]} = Runbooks.plan_of(templ, i)

      # No signal of the runbook's senders in the incident: no match.
      only_app = %{rb.(%{}) | executor: "probe:other"}
      assert :none = Runbooks.match(i, ["probe:k8s", "probe:other"], [only_app])
    end

    test "kind, source and subject must match" do
      rbs = [%{name: "x", patient: :any, kind: "crash", source: "a", steps: []}]
      assert :none = Runbooks.match(incident(%{}), ["patient:pz"], rbs)
      assert :none = Runbooks.match(incident(%{kind: "crash", source: "b"}), ["patient:pz"], rbs)

      assert {:ok, _} =
               Runbooks.match(incident(%{kind: "crash", source: "a"}), ["patient:pz"], rbs)
    end

    test "a runbook matches only signals from its senders, by default its executor's kind" do
      crash = incident(%{kind: "crash", source: "deployment/x"})
      operator = %{name: "k8s", patient: "pz", kind: "crash", executor: :probe, steps: []}
      in_app = %{name: "app", patient: "pz", kind: "crash", steps: []}

      # The patient's own probe can't trigger the operator's runbook, and the
      # operator (or an ingest token) can't trigger the patient's.
      assert :none = Runbooks.match(crash, ["patient:pz"], [operator])
      assert :none = Runbooks.match(crash, ["patient:pz", "ingest:token-1"], [operator])

      assert {:ok, %{executor: :probe}} =
               Runbooks.match(crash, ["patient:pz", "probe:k8s"], [operator])

      assert :none =
               Runbooks.match(crash, ["probe:k8s", "ingest:token-1", "patient:other"], [in_app])

      assert {:ok, %{executor: :patient}} = Runbooks.match(crash, ["patient:pz"], [in_app])
      assert :none = Runbooks.match(crash, [], [in_app])

      # Senders named explicitly, kinds or exact principals.
      assert {:ok, _} =
               Runbooks.match(crash, ["ingest:token-1"], [Map.put(in_app, :senders, [:ingest])])

      exact = Map.merge(operator, %{executor: "probe:k8s", senders: ["probe:k8s"]})
      assert :none = Runbooks.match(crash, ["probe:other"], [exact])
      assert {:ok, %{executor: "probe:k8s"}} = Runbooks.match(crash, ["probe:k8s"], [exact])

      # A plaintext loopback probe proves nothing: it is any kind, for its patient only.
      assert {:ok, _} = Runbooks.match(crash, ["loopback:pz"], [operator])
      assert :none = Runbooks.match(crash, ["loopback:other"], [in_app])
    end

    test "the shipped rollback runbook is triggered and run by heal-k8s only" do
      shipped = Application.fetch_env!(:healer, :runbooks)
      crash = %Incident{patient: "checkout", kind: "crash", source: "deployment/checkout"}

      assert {:ok, %{name: "checkout/crash_loop_after_deploy", executor: "probe:k8s"}} =
               Runbooks.match(crash, ["probe:k8s"], shipped)

      # Another multi-patient probe allowed for checkout, or checkout's own app,
      # can't make heal-k8s roll the deployment back.
      assert :none = Runbooks.match(crash, ["probe:other"], shipped)
      assert :none = Runbooks.match(crash, ["patient:checkout", "ingest:token-1"], shipped)

      # The kind demo's heal-k8s streams over plaintext loopback: still matched.
      assert {:ok, %{executor: "probe:k8s"}} =
               Runbooks.match(crash, ["loopback:checkout"], shipped)

      refute Runbooks.allows?("probe:k8s", "probe:other", "checkout")
      assert Runbooks.allows?("probe:k8s", "loopback:checkout", "checkout")
      refute Runbooks.allows?("probe:k8s", "loopback:other", "checkout")
      assert Runbooks.allows?("patient:checkout", "loopback:checkout", "checkout")
      refute Runbooks.allows?("patient:other", "loopback:checkout", "checkout")
      refute Runbooks.allows?("ingest:token-1", "loopback:checkout", "checkout")
    end

    test "allows? goes by the principal, and allows no one for an unknown kind" do
      assert Runbooks.allows?(:patient, "patient:pz", "pz")
      refute Runbooks.allows?(:patient, "patient:pz", "other")
      refute Runbooks.allows?(:patient, "probe:k8s", "pz")
      assert Runbooks.allows?(:probe, "probe:k8s", "pz")
      refute Runbooks.allows?(:probe, "patient:pz", "pz")
      refute Runbooks.allows?(:operator, "probe:k8s", "pz")
      refute Runbooks.allows?(:probe, nil, "pz")

      for who <- [:patient, :probe, "probe:k8s"],
          do: assert(Runbooks.load_executor(Runbooks.dump_executor(who)) == who)

      assert Runbooks.load_executor(nil) == :patient
    end
  end

  describe "intent log" do
    # The dev scripts ask this of the tests' published key to find a dev
    # database written with it (tools/dev/intent_log_key.exs).
    test "tells which key its first keyed entry was chained with" do
      key = Application.fetch_env!(:healer, :intent_log)[:key]
      tamper(fn -> Repo.delete_all(IntentEntry) end)
      assert IntentLog.first_keyed_with?(key) == :empty
      {:ok, _} = IntentLog.append(nil, "proposed", %{why: :level_2})
      assert IntentLog.first_keyed_with?(key) == true
      assert IntentLog.first_keyed_with?(String.duplicate("k", 32)) == false
    end

    test "entries chain; any edit breaks verification at that entry" do
      {:ok, a} = IntentLog.append(nil, "proposed", %{steps: [%{remedy: :bump}], why: :level_2})
      {:ok, b} = IntentLog.append(nil, "applied", %{step: 0})
      assert b.seq == a.seq + 1 and b.prev_hash == a.hash
      assert :ok = IntentLog.verify()

      tamper(fn ->
        Repo.update_all(from(e in IntentEntry, where: e.seq == ^a.seq),
          set: [data: %{"steps" => [], "why" => "level_2"}]
        )
      end)

      assert {:error, {:broken_at, seq}} = IntentLog.verify()
      assert seq == a.seq
    end

    # What someone with the database's owner rights could do: switch the
    # append-only triggers off (inside the test's transaction, rolled back).
    defp tamper(fun) do
      Repo.query!("ALTER TABLE intent_log DISABLE TRIGGER USER")
      fun.()
      Repo.query!("ALTER TABLE intent_log ENABLE TRIGGER USER")
    end

    test "probe-sent strings with NUL or invalid UTF-8 are stored cleaned; the log keeps running" do
      pid = Process.whereis(IntentLog)
      detail = "bad" <> <<0>> <> "bytes" <> <<0xFF, 0xFE>> <> String.duplicate("x", 5_000)

      {:ok, e} =
        IntentLog.append(nil, "step_result", %{
          "detail" => detail,
          "nested" => [%{("k" <> <<0>>) => "v" <> <<0>>}],
          "odd" => {:a, self()}
        })

      stored = Repo.get_by!(IntentEntry, seq: e.seq)
      assert stored.data["detail"] =~ "bad\uFFFDbytes\uFFFD"
      refute stored.data["detail"] =~ <<0>>
      assert byte_size(stored.data["detail"]) <= 2_000
      assert [%{"k\uFFFD" => "v\uFFFD"}] = stored.data["nested"]
      assert is_binary(stored.data["odd"])
      assert :ok = IntentLog.verify()
      assert Process.whereis(IntentLog) == pid
      assert {:ok, _} = IntentLog.append(nil, "applied", %{step: 0})
    end

    test "strings are capped by bytes, not graphemes" do
      # One grapheme of 200 KB: a base character and combining marks.
      huge = "a" <> String.duplicate("\u0301", 100_000)
      {:ok, e} = IntentLog.append(nil, "step_result", %{huge => huge, "list" => [huge]})

      stored = Repo.get_by!(IntentEntry, seq: e.seq)
      assert byte_size(Jason.encode!(stored.data)) < 8_000
      assert Enum.all?(Map.keys(stored.data), &(byte_size(&1) <= 2_000 and String.valid?(&1)))
      assert :ok = IntentLog.verify()
    end

    test "numbers jsonb gives back changed (-0.0, 1.0e20) still verify" do
      data = %{
        "zero" => -0.0,
        "big" => 1.0e20,
        "wide" => 1.5e16,
        "small" => 1.0e-7,
        "x" => 123.45
      }

      {:ok, e} = IntentLog.append(nil, "step_result", %{"vitals" => [data], "v" => -0.0})
      assert :ok = IntentLog.verify()

      stored = Repo.get_by!(IntentEntry, seq: e.seq)
      assert stored.data["v"] === 0.0
      assert [%{"big" => 100_000_000_000_000_000_000, "small" => 1.0e-7}] = stored.data["vitals"]
    end

    test "an entry hashed with -0.0 or 1.0e20 before numbers were canonical still verifies" do
      key = Application.get_env(:healer, :intent_log)[:key]
      at = DateTime.utc_now()
      prev = IntentLog.head().hash
      seq = IntentLog.head().seq + 1
      # As the healer hashed it then; jsonb stores 0.0 and an integer.
      hashed = [["big", 1.0e20], ["n", 2], ["v", -0.0]]
      canonical = Jason.encode!([seq, nil, "step_result", hashed, DateTime.to_iso8601(at)])

      Repo.insert!(%IntentEntry{
        seq: seq,
        event: "step_result",
        data: %{"v" => -0.0, "big" => 1.0e20, "n" => 2},
        at: at,
        prev_hash: prev,
        hash: :crypto.mac(:hmac, :sha384, key, prev <> canonical),
        alg: "hmac-sha384"
      })

      {:ok, _} = IntentLog.append(nil, "applied", %{step: 0})
      assert :ok = IntentLog.verify()
    end

    test "verify reads the chain in pages, and an anchor anywhere in it holds" do
      put_intent_cfg(verify_page: 2)
      entries = for i <- 1..5, do: elem(IntentLog.append(nil, "applied", %{step: i}), 1)
      third = Enum.at(entries, 2)
      assert :ok = IntentLog.verify()
      assert :ok = IntentLog.verify(anchor: %{seq: third.seq, hash: third.hash})
      assert {:error, {:anchor, _}} = IntentLog.verify(anchor: %{seq: third.seq, hash: "x"})
      assert {:error, {:anchor, _}} = IntentLog.verify(anchor: %{seq: 10_000, hash: third.hash})
    end

    test "the database refuses to change or remove entries" do
      {:ok, a} = IntentLog.append(nil, "proposed", %{})

      assert_raise Postgrex.Error, ~r/append-only/, fn ->
        Repo.query!("UPDATE intent_log SET event = 'x' WHERE seq = $1", [a.seq])
      end
    end

    test "deletes and truncation are refused too" do
      {:ok, a} = IntentLog.append(nil, "proposed", %{})

      assert_raise Postgrex.Error, ~r/append-only/, fn ->
        Repo.query!("DELETE FROM intent_log WHERE seq = $1", [a.seq])
      end
    end

    test "truncation is refused" do
      IntentLog.append(nil, "proposed", %{})

      assert_raise Postgrex.Error, ~r/append-only/, fn ->
        Repo.query!("TRUNCATE intent_log")
      end
    end

    test "entries are keyed: a chain rewritten without the key doesn't verify" do
      {:ok, a} = IntentLog.append(nil, "proposed", %{})
      assert a.alg == "hmac-sha384"
      assert :ok = IntentLog.verify()

      cfg = Application.get_env(:healer, :intent_log)
      Application.put_env(:healer, :intent_log, key: String.duplicate("k", 32))
      on_exit(fn -> Application.put_env(:healer, :intent_log, cfg) end)
      assert {:error, {:broken_at, _}} = IntentLog.verify()
    end

    test "unkeyed entries verify only as a prefix, never after a keyed one" do
      genesis = :binary.copy(<<0>>, 48)
      at = DateTime.utc_now()
      seq0 = IntentLog.head().seq

      legacy = fn seq, prev ->
        canonical = Jason.encode!([seq, nil, "old", [], DateTime.to_iso8601(at)])
        hash = :crypto.hash(:sha384, prev <> canonical)

        Repo.insert!(%IntentEntry{
          seq: seq,
          event: "old",
          data: %{},
          at: at,
          prev_hash: prev,
          hash: hash,
          alg: "sha384"
        })
      end

      assert seq0 == 0, "the sandboxed log starts empty"
      put_intent_cfg(legacy_unkeyed_until: 1)
      old = legacy.(1, genesis)
      {:ok, _} = IntentLog.append(nil, "new", %{})
      assert :ok = IntentLog.verify()
      legacy.(old.seq + 2, IntentLog.head().hash)
      assert {:error, {:broken_at, seq}} = IntentLog.verify()
      assert seq == old.seq + 2
    end

    test "a chain rewritten entirely with unkeyed entries doesn't verify" do
      genesis = :binary.copy(<<0>>, 48)
      at = DateTime.utc_now()

      Enum.reduce(1..3, genesis, fn seq, prev ->
        canonical = Jason.encode!([seq, nil, "forged", [], DateTime.to_iso8601(at)])
        hash = :crypto.hash(:sha384, prev <> canonical)

        Repo.insert!(%IntentEntry{
          seq: seq,
          event: "forged",
          data: %{},
          at: at,
          prev_hash: prev,
          hash: hash,
          alg: "sha384"
        })

        hash
      end)

      # No legacy prefix is configured: unkeyed entries are never accepted.
      assert {:error, {:broken_at, 1}} = IntentLog.verify()
      # Even with one allowed, the entries past it don't verify.
      put_intent_cfg(legacy_unkeyed_until: 1)
      assert {:error, {:broken_at, 2}} = IntentLog.verify()
    end

    test "an entry with an unknown algorithm never verifies" do
      genesis = :binary.copy(<<0>>, 48)

      Repo.insert!(%IntentEntry{
        seq: 1,
        event: "forged",
        data: %{},
        at: DateTime.utc_now(),
        prev_hash: genesis,
        hash: <<>>,
        alg: "none"
      })

      assert {:error, {:broken_at, 1}} = IntentLog.verify()
    end

    defp put_intent_cfg(extra) do
      cfg = Application.get_env(:healer, :intent_log)
      Application.put_env(:healer, :intent_log, Keyword.merge(cfg, extra))
      on_exit(fn -> Application.put_env(:healer, :intent_log, cfg) end)
    end

    test "an anchored head shows entries cut off the end" do
      {:ok, _} = IntentLog.append(nil, "a", %{})
      {:ok, b} = IntentLog.append(nil, "b", %{})
      anchor = IntentLog.head()
      assert anchor == %{seq: b.seq, hash: b.hash}
      assert :ok = IntentLog.verify(anchor: anchor)

      tamper(fn -> Repo.query!("DELETE FROM intent_log WHERE seq = $1", [b.seq]) end)
      assert :ok = IntentLog.verify()
      assert {:error, {:anchor, _}} = IntentLog.verify(anchor: anchor)
    end
  end

  describe "health" do
    test "unknown without a probe; degraded after a failure; healthy since", %{patient: p} do
      assert Health.verdict(p) == :unknown
      {:ok, _} = Registry.register(Healer.SessionRegistry, p, %{})
      assert Health.verdict(p) == :healthy

      {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash}))
      assert Health.verdict(p) == :degraded
      assert Health.verdict(p, since: DateTime.add(DateTime.utc_now(), 1)) == :healthy
      Registry.unregister(Healer.SessionRegistry, p)
    end

    test "with senders, only failures from those principals count", %{patient: p} do
      {:ok, _} = Registry.register(Healer.SessionRegistry, p, %{})
      {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash}), "patient:" <> p)

      assert Health.verdict(p, senders: ["probe:k8s"]) == :healthy
      assert Health.verdict(p, senders: [:probe, :ingest]) == :healthy
      assert Health.verdict(p, senders: ["probe:k8s", :patient]) == :degraded
      assert Health.verdict(p, senders: []) == :healthy
      assert Health.verdict(p) == :degraded

      {:ok, _} = Healer.Triage.ingest(signal(p, %{id: "k-1", kind: :crash}), "probe:k8s")
      assert Health.verdict(p, senders: ["probe:k8s"]) == :degraded
      Registry.unregister(Healer.SessionRegistry, p)
    end

    test "a treatment is verified with its runbook's senders and its executor" do
      assert Runbooks.verifiers(["probe:k8s"], "probe:k8s") == ["probe:k8s"]

      assert Runbooks.verifiers(["ingest", "probe:k8s"], "probe") == [
               :ingest,
               "probe:k8s",
               :probe
             ]

      # A treatment from before senders were stored: its executor only.
      assert Runbooks.verifiers(nil, nil) == [:patient]
      crash = %Incident{patient: "pz", kind: "crash", source: "s"}
      rb = %{name: "a", patient: "pz", kind: "crash", steps: []}
      assert {:ok, %{senders: [:patient]}} = Runbooks.match(crash, ["patient:pz"], [rb])
    end

    test "a future-dated failure is clamped to its arrival, so it can't hold a patient degraded",
         %{patient: p} do
      {:ok, _} = Registry.register(Healer.SessionRegistry, p, %{})
      year_ahead = DateTime.add(DateTime.utc_now(), 365 * 86_400)
      {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash, at: year_ahead}))

      [e] = Repo.all(from e in Healer.Incidents.SignalEvent, where: e.patient == ^p)
      assert DateTime.diff(e.occurred_at, e.received_at, :millisecond) <= 30_000

      assert Health.verdict(p) == :degraded
      assert Health.verdict(p, since: DateTime.add(DateTime.utc_now(), 60)) == :healthy
      Registry.unregister(Healer.SessionRegistry, p)
    end
  end
end
