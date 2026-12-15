defmodule Healer.Healing.ContractHealthTest do
  @moduledoc """
  Health contracts over stored signals: the verdict, its evidence, senders
  and windows, breaches raised by the watch, runbooks for a breach, and a
  heal triggered by latency (not a crash) and verified by the contract, over
  real gRPC with a real probe's vitals.
  """
  use Healer.DataCase, async: false

  import Ecto.Query

  alias Healer.Healing
  alias Healer.Healing.Contract.Watch
  alias Healer.Healing.{Contracts, Health, IntentLog, Runbooks, Signer}
  alias Healer.Incidents.Incident
  alias Healer.TestRemedies

  @moduletag :capture_log
  @port 17_452

  setup do
    before = Contracts.all()
    on_exit(fn -> Contracts.put(before) end)
    :ok
  end

  defp contract!(patient, rules, extra \\ %{}) do
    {:ok, cs} = Contracts.validate([Map.merge(%{patient: patient, rules: rules}, extra)])
    Contracts.put(cs)
  end

  defp contracts!(patients) do
    {:ok, cs} =
      Contracts.validate(
        for q <- patients, do: %{patient: q, rules: [%{name: "lat", vital: "charge", above: 1}]}
      )

    Contracts.put(cs)
  end

  defp connected(p), do: {:ok, _} = Registry.register(Healer.SessionRegistry, p, %{})

  defp vital(p, name, data, opts \\ []) do
    s =
      signal(p, %{
        kind: :vital,
        source: name,
        severity: :info,
        data: data,
        at: Keyword.get(opts, :at, DateTime.utc_now())
      })

    {:ok, _} = Healer.Triage.ingest(s, Keyword.get(opts, :sender, "patient:" <> p))
  end

  defp rules(e), do: Map.new(e.rules, &{&1.rule, &1})

  describe "the verdict" do
    test "no probe: unknown, whatever the contract says", %{patient: p} do
      contract!(p, [%{name: "lat", vital: "x", above: 1}])
      assert %{verdict: :unknown, rules: [], why: "no probe connected"} = Health.evaluate(p)
    end

    test "a vital over its threshold is degraded, with the evidence", %{patient: p} do
      contract!(p, [%{name: "lat", vital: "charge", agg: :p95, above: 800}])
      connected(p)

      assert %{
               verdict: :healthy,
               rules: [
                 %{rule: "failures"},
                 %{rule: "stuck_rollout"},
                 %{rule: "lat", missing: true}
               ]
             } = Health.evaluate(p)

      for v <- [100, 200, 900], do: vital(p, "charge", %{"value" => v})

      e = Health.evaluate(p)
      assert e.verdict == :degraded

      assert %{verdict: :degraded, value: 900, threshold: 800, samples: 3, window_ms: 60_000} =
               rules(e)["lat"]

      assert %{verdict: :healthy, value: 0} = rules(e)["failures"]
      assert Health.verdict(p) == :degraded
      # Another vital or another patient's readings don't count.
      assert Health.verdict(p, only: ["failures"]) == :healthy
    end

    test "a stuck rollout is degraded while it is reported, healthy once it no longer is",
         %{patient: p} do
      connected(p)
      assert Health.verdict(p) == :healthy

      stuck = fn at ->
        s =
          signal(p, %{
            kind: :vital,
            source: "deployment/checkout",
            subject: "rollout",
            severity: :error,
            at: at
          })

        {:ok, _} = Healer.Triage.ingest(s, "probe:heal-k8s")
      end

      stuck.(DateTime.utc_now())
      e = Health.evaluate(p)
      assert e.verdict == :degraded
      assert %{verdict: :degraded, value: 1} = rules(e)["stuck_rollout"]
      assert %{verdict: :healthy} = rules(e)["failures"]

      # After a fix, only a new report counts: the rollout that completed is healthy.
      fixed = DateTime.utc_now()
      assert Health.verdict(p, since: fixed) == :healthy
      # Another vital about another subject is no stuck rollout.
      vital(p, "deployment/checkout", %{"value" => 1})
      assert Health.verdict(p, since: fixed) == :healthy
      # A contract that turns the built-in rules off turns this one off too.
      contract!(p, [%{name: "lat", vital: "charge", above: 1}], %{builtin: false})
      assert Health.verdict(p) == :healthy
    end

    test "since: and the window; absent looks at its whole window", %{patient: p} do
      contract!(p, [
        %{name: "lat", vital: "charge", above: 800, window_ms: 5_000},
        %{name: "hb", absent: "heartbeat", window_ms: 5_000}
      ])

      connected(p)
      old = DateTime.add(DateTime.utc_now(), -10, :second)
      vital(p, "charge", %{"value" => 900}, at: old)
      vital(p, "heartbeat", %{"value" => 1}, at: old)

      e = Health.evaluate(p)
      assert %{verdict: :healthy, missing: true} = rules(e)["lat"]
      assert %{verdict: :degraded} = rules(e)["hb"]

      vital(p, "charge", %{"value" => 900})
      vital(p, "heartbeat", %{"value" => 1})
      assert %{verdict: :degraded} = rules(Health.evaluate(p))["lat"]

      later = DateTime.add(DateTime.utc_now(), 1, :second)
      e = Health.evaluate(p, since: later)
      assert %{verdict: :healthy, missing: true} = rules(e)["lat"]
      # The heartbeat from before `since` still shows the patient alive.
      assert %{verdict: :healthy} = rules(e)["hb"]
      # require: the rule must have readings.
      assert Health.verdict(p, since: later, require: "lat") == :unknown
    end

    test "senders: only those principals' readings count; the healer's own never do",
         %{patient: p} do
      contract!(p, [%{name: "lat", vital: "charge", above: 800}])
      connected(p)
      vital(p, "charge", %{"value" => 900}, sender: "ingest:token-1")

      assert Health.verdict(p) == :degraded
      assert Health.verdict(p, senders: [:ingest]) == :degraded
      assert Health.verdict(p, senders: [:patient]) == :healthy
      assert Health.verdict(p, senders: [:patient], require: "lat") == :unknown
      assert Health.breached?(p, "lat", [:ingest])
      refute Health.breached?(p, "lat", [:patient])
      refute Health.breached?(p, "nope", [:ingest])

      q = "contract-only-#{p}"
      contract!(q, [%{name: "lat", vital: "charge", above: 800}, %{name: "c", count: ["vital"]}])
      connected(q)
      vital(q, "charge", %{"value" => 900}, sender: Health.contract_sender())
      assert Health.verdict(q) == :healthy
    end

    test "count rules: kinds, source, subject and severity", %{patient: p} do
      contract!(
        p,
        [%{name: "errs", count: ["log"], source: "api", min_severity: :error, at_least: 2}],
        %{builtin: false}
      )

      connected(p)
      log = &signal(p, %{kind: :log, source: &1, severity: &2})
      {:ok, _} = Healer.Triage.ingest(log.("api", :warning))
      {:ok, _} = Healer.Triage.ingest(log.("other", :error))
      {:ok, _} = Healer.Triage.ingest(log.("api", :error))
      assert %{verdict: :healthy, value: 1} = rules(Health.evaluate(p))["errs"]
      {:ok, _} = Healer.Triage.ingest(log.("api", :critical))
      assert %{verdict: :degraded, value: 2} = rules(Health.evaluate(p))["errs"]
      # A crash is not in this contract (builtin: false).
      assert [_] = Health.evaluate(p).rules
    end

    test "error rates from two counters, and the histogram readings of an event vital",
         %{patient: p} do
      contract!(p, [
        %{name: "e2", error_rate: %{errors: "req.errors", total: "req.total"}, above: 0.1},
        %{name: "e1", error_rate: "charge", above: 0.1},
        %{name: "p95", vital: "charge", agg: :p95, above: 250},
        %{name: "sub", vital: "charge", subject: "eu", above: 0}
      ])

      connected(p)
      cum = &%{"value" => &1, "cumulative" => true, "series" => "s"}
      vital(p, "req.total", cum.(100))
      vital(p, "req.errors", cum.(0))
      vital(p, "req.total", cum.(120))
      vital(p, "req.errors", cum.(5))

      vital(p, "charge", %{
        "count" => 10,
        "errors" => 0,
        "bounds" => [100, 500],
        "buckets" => [9, 1, 0]
      })

      e = rules(Health.evaluate(p))
      assert %{verdict: :degraded, value: 0.25, errors: 5, total: 20} = e["e2"]
      assert %{verdict: :healthy, value: 0} = e["e1"]
      # rank 9.5 of 10: in (100, 500], half of its one event: 300
      assert %{verdict: :degraded, value: 300, events: 10} = e["p95"]
      assert %{verdict: :healthy, missing: true} = e["sub"]
    end

    test "an adapter's answer, error or exception", %{patient: p} do
      contract!(p, [
        %{name: "ok", adapter: __MODULE__.Adapter, args: %{"answer" => "degraded"}},
        %{name: "err", adapter: __MODULE__.Adapter, args: %{"answer" => "error"}},
        %{name: "raise", adapter: __MODULE__.Adapter, args: %{"answer" => "raise"}},
        %{name: "odd", adapter: __MODULE__.Adapter, args: %{"answer" => "odd"}},
        %{name: "exit", adapter: __MODULE__.Adapter, args: %{"answer" => "exit"}}
      ])

      connected(p)
      vital(p, "x", %{"value" => 3})
      e = rules(Health.evaluate(p))
      assert %{verdict: :degraded, evidence: evidence} = e["ok"]
      assert evidence =~ "readings: 1"
      assert %{verdict: :unknown, error: _} = e["err"]
      assert %{verdict: :unknown, error: "evaluation failed"} = e["raise"]
      assert %{verdict: :unknown} = e["odd"]
      assert %{verdict: :unknown, error: "evaluation failed"} = e["exit"]
    end

    test "a reading's fields are fetched only in a usable shape and size", %{patient: p} do
      contract!(p, [%{name: "f", adapter: __MODULE__.Adapter, args: %{"answer" => "fetched"}}])
      connected(p)

      vital(p, "x", %{
        "value" => 7,
        "count" => String.duplicate("9", 100),
        "bounds" => List.duplicate(String.duplicate("b", 100), 64),
        "buckets" => [1, 2],
        "series" => String.duplicate("s", 65),
        "cumulative" => true
      })

      assert %{verdict: :healthy, evidence: e} = rules(Health.evaluate(p))["f"]
      assert e =~ ~s("value" => 7)
      assert e =~ ~s("count" => nil)
      assert e =~ ~s("bounds" => nil)
      assert e =~ ~s("buckets" => 2)
      assert e =~ ~s("series" => nil)
      assert e =~ ~s("cumulative" => true)
    end

    test "a reading's size is its text's: short numbers that print long are no reading",
         %{patient: p} do
      contract!(p, [%{name: "f", adapter: __MODULE__.Adapter, args: %{"answer" => "fetched"}}])
      connected(p)

      # 1.0e308 is a few bytes in jsonb but 309 digits as text.
      vital(p, "x", %{
        "value" => 1.0e308,
        "count" => 1.0e-300,
        "errors" => 12.5,
        "bounds" => List.duplicate(1.0e308, 64),
        "buckets" => List.duplicate(1.0e30, 8)
      })

      assert %{verdict: :healthy, evidence: e} = rules(Health.evaluate(p))["f"]
      assert e =~ ~s("value" => nil)
      assert e =~ ~s("count" => nil)
      assert e =~ ~s("errors" => 12.5)
      assert e =~ ~s("bounds" => nil)
      assert e =~ ~s("buckets" => 8)
    end

    test "an evaluation past its deadline is unknown", %{patient: p} do
      prev = Application.get_env(:healer, :contract_eval)
      Application.put_env(:healer, :contract_eval, timeout_ms: 100)
      on_exit(fn -> Application.put_env(:healer, :contract_eval, prev) end)

      contract!(p, [%{name: "slow", adapter: __MODULE__.Adapter, args: %{"answer" => "slow"}}])
      connected(p)
      assert %{verdict: :unknown, why: "evaluation timed out"} = Health.evaluate(p)
    end

    test "at most max_samples readings, the newest", %{patient: p} do
      prev = Application.get_env(:healer, :contract_eval)
      Application.put_env(:healer, :contract_eval, max_samples: 2)
      on_exit(fn -> Application.put_env(:healer, :contract_eval, prev) end)

      contract!(p, [%{name: "first", vital: "x", agg: :delta, above: 0}])
      connected(p)
      now = DateTime.utc_now()

      for {v, ago} <- [{1000, 3}, {1, 2}, {2, 1}],
          do: vital(p, "x", %{"value" => v}, at: DateTime.add(now, -ago, :second))

      assert %{value: 1, samples: 2} = rules(Health.evaluate(p))["first"]
    end
  end

  defmodule Adapter do
    @moduledoc false
    @behaviour Healer.Healing.Contract.Adapter

    @impl true
    def evaluate(%{"answer" => "degraded"}, ctx),
      do: {:ok, :degraded, %{readings: length(ctx.readings.("x"))}}

    # What the engine fetched of a reading.
    def evaluate(%{"answer" => "fetched"}, ctx) do
      [r] = ctx.readings.("x")
      {:ok, :healthy, Map.new(r, fn {k, v} -> {k, if(is_list(v), do: length(v), else: v)} end)}
    end

    def evaluate(%{"answer" => "error"}, _ctx), do: {:error, :opa_down}
    def evaluate(%{"answer" => "raise"}, _ctx), do: raise("boom")
    def evaluate(%{"answer" => "odd"}, _ctx), do: :yes
    def evaluate(%{"answer" => "exit"}, _ctx), do: exit(:db_gone)

    # Slow over everyone's readings; degraded over the runbook's senders'.
    def evaluate(%{"answer" => "slow_all"}, %{senders: nil}) do
      Process.sleep(2_000)
      {:ok, :healthy, %{}}
    end

    def evaluate(%{"answer" => "slow_all"}, _ctx), do: {:ok, :degraded, %{}}

    def evaluate(%{"answer" => "slow"}, _ctx) do
      Process.sleep(1_000)
      {:ok, :healthy, %{}}
    end
  end

  describe "the watch" do
    test "a breach becomes a signal from the healer, repeated only after repeat_ms",
         %{patient: p} do
      contract!(p, [%{name: "lat", vital: "charge", above: 800, severity: :critical}])
      connected(p)
      assert {p, "lat"} not in Watch.check()

      vital(p, "charge", %{"value" => 900})
      assert {p, "lat"} in Watch.check()
      assert {p, "lat"} not in Watch.check()

      [i] = Repo.all(from i in Incident, where: i.patient == ^p and i.source == "contract/lat")
      assert i.kind == "vital" and i.severity == "critical"

      [e] = Repo.all(from e in Healer.Incidents.SignalEvent, where: e.incident_id == ^i.id)
      assert e.sender == "healer:contract"
      assert %{"rule" => "last(charge) > 800", "value" => 900, "op" => ">"} = e.data
      # The breach signal itself never feeds a rule.
      assert Health.verdict(p, only: ["lat"]) == :degraded

      prev = Application.get_env(:healer, :contract_watch)
      Application.put_env(:healer, :contract_watch, Keyword.put(prev, :repeat_ms, 0))
      on_exit(fn -> Application.put_env(:healer, :contract_watch, prev) end)
      assert {p, "lat"} in Watch.check()
    end

    test "readings from a principal a runbook leaves out can't hide a breach", %{patient: p} do
      runbooks = Application.get_env(:healer, :runbooks)
      on_exit(fn -> Application.put_env(:healer, :runbooks, runbooks) end)

      contract!(p, [
        %{name: "lat", vital: "charge", above: 800},
        %{name: "k8s", vital: "pods", above: 5}
      ])

      connected(p)
      before = DateTime.add(DateTime.utc_now(), -2, :second)

      # The patient's own reading breaches; a newer one from an ingest token
      # looks healthy, so over every sender the rule is not breached.
      vital(p, "charge", %{"value" => 900}, at: before)
      vital(p, "charge", %{"value" => 100}, sender: "ingest:token-1")
      assert Health.verdict(p, only: ["lat"]) == :healthy
      assert {p, "lat"} in Watch.check()

      # The same for a runbook's own senders.
      Application.put_env(:healer, :runbooks, [
        %{name: "k8s", patient: p, contract: "k8s", senders: ["probe:k8s"], steps: []}
      ])

      vital(p, "pods", %{"value" => 9}, at: before, sender: "probe:k8s")
      vital(p, "pods", %{"value" => 1}, sender: "ingest:token-1")
      assert Health.verdict(p, only: ["k8s"]) == :healthy
      assert {p, "k8s"} in Watch.check()

      i = Repo.one!(from i in Incident, where: i.patient == ^p and i.source == "contract/k8s")
      assert {:ok, %{name: "k8s"}} = Runbooks.match(i, ["healer:contract"])
    end

    test "another sender's silence on a vital is no breach while its heartbeats come in",
         %{patient: p} do
      contract!(p, [
        %{name: "hb", absent: "heartbeat", window_ms: 60_000, senders: ["ingest:collector"]}
      ])

      connected(p)

      # The heartbeat comes through an ingest token; the app itself only logs.
      vital(p, "heartbeat", %{"value" => 1}, sender: "ingest:collector")
      {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :log, severity: :info}), "patient:" <> p)
      vital(p, "other", %{"value" => 1}, sender: "ingest:noisy")

      refute {p, "hb"} in Watch.check()
    end

    test "a sender the rule doesn't name can't fill the window its senders left empty",
         %{patient: p} do
      contract!(p, [
        %{name: "hb", absent: "heartbeat", window_ms: 60_000},
        %{name: "hb2", absent: "heartbeat2", window_ms: 60_000, senders: ["ingest:collector"]}
      ])

      connected(p)

      # The patient's own heartbeat stopped; another token sends one in its
      # name. The collector's stopped too; the patient's app sends that one.
      vital(p, "heartbeat", %{"value" => 1}, sender: "ingest:other")
      vital(p, "heartbeat2", %{"value" => 1})

      sent = Watch.check()
      assert {p, "hb"} in sent
      assert {p, "hb2"} in sent

      # Sent by whom the rules name: no breach.
      vital(p, "heartbeat", %{"value" => 1})
      vital(p, "heartbeat2", %{"value" => 1}, sender: "ingest:collector")
      Process.sleep(1)
      :sys.replace_state(Watch, &%{&1 | last: %{}})
      sent = Watch.check()
      refute {p, "hb"} in sent
      refute {p, "hb2"} in sent
    end

    test "one sender's healthy readings can't hide another's breach, runbook or not",
         %{patient: p} do
      contract!(p, [%{name: "pods", vital: "pods", above: 5}])
      connected(p)
      before = DateTime.add(DateTime.utc_now(), -2, :second)

      # The operator probe reports the breach; a newer reading from an ingest
      # token looks healthy. No runbook names either.
      vital(p, "pods", %{"value" => 9}, at: before, sender: "probe:k8s")
      vital(p, "pods", %{"value" => 1}, sender: "ingest:noisy")
      assert Health.verdict(p, only: ["pods"]) == :healthy
      assert {p, "pods"} in Watch.check()
    end

    test "many senders' newer healthy readings can't keep an older sender's breach out",
         %{patient: p} do
      contract!(p, [%{name: "pods", vital: "pods", above: 5}])
      connected(p)
      before = DateTime.add(DateTime.utc_now(), -2, :second)

      # The operator probe reports the breach; 20 ingest tokens report
      # healthy readings after it, so it is never among the newest 8.
      vital(p, "pods", %{"value" => 9}, at: before, sender: "probe:k8s")
      for i <- 1..20, do: vital(p, "pods", %{"value" => 1}, sender: "ingest:noisy-#{i}")

      assert Enum.any?(1..3, fn _ -> {p, "pods"} in Watch.check() end)
    end

    test "the gate's verdict counts the runbook's senders too: excluded readings hide nothing",
         %{patient: p} do
      runbooks = Application.get_env(:healer, :runbooks)
      healing = Application.fetch_env!(:healer, :healing)

      on_exit(fn ->
        Application.put_env(:healer, :runbooks, runbooks)
        Application.put_env(:healer, :healing, healing)
      end)

      Application.put_env(
        :healer,
        :healing,
        Keyword.merge(healing, enabled: true, mode: :observe)
      )

      Application.put_env(:healer, :runbooks, [
        %{name: "lat", patient: p, contract: "lat", steps: [%{remedy: "bump", params: %{}}]}
      ])

      contract!(p, [%{name: "lat", vital: "charge", above: 800}])
      {:ok, d} = HealCore.Remedy.descriptor(TestRemedies.Bump)

      {:ok, _} =
        Registry.register(Healer.SessionRegistry, p, %{
          session_id: "s",
          principal: "patient:" <> p,
          descriptors: [Map.put(d, :name, "bump")]
        })

      # The patient's own reading breaches; a newer one from an ingest token
      # (which the runbook doesn't trust) looks healthy.
      vital(p, "charge", %{"value" => 900}, at: DateTime.add(DateTime.utc_now(), -2, :second))
      vital(p, "charge", %{"value" => 100}, sender: "ingest:token-1")
      assert Health.verdict(p, only: ["lat"]) == :healthy
      assert {p, "lat"} in Watch.check()
      Healing.sync()

      assert [t] = Healing.treatments(p)
      assert t.decision == "suggest", t.reason
    end

    test "one sender set slow to evaluate doesn't discard the others' breaches",
         %{patient: p} do
      prev = Application.get_env(:healer, :contract_watch)
      runbooks = Application.get_env(:healer, :runbooks)

      on_exit(fn ->
        Application.put_env(:healer, :contract_watch, prev)
        Application.put_env(:healer, :runbooks, runbooks)
      end)

      Application.put_env(
        :healer,
        :contract_watch,
        Keyword.merge(prev, patient_timeout_ms: 1_000)
      )

      Application.put_env(:healer, :runbooks, [
        %{name: "op", patient: p, contract: "a", executor: "probe:k8s", steps: []}
      ])

      contract!(p, [%{name: "a", adapter: __MODULE__.Adapter, args: %{"answer" => "slow_all"}}])
      connected(p)
      assert {p, "a"} in Watch.check()
    end

    test "rounds rotate through the patients past max_patients", %{patient: p} do
      prev = Application.get_env(:healer, :contract_watch)
      on_exit(fn -> Application.put_env(:healer, :contract_watch, prev) end)

      Application.put_env(
        :healer,
        :contract_watch,
        Keyword.merge(prev, max_patients: 1, repeat_ms: 0)
      )

      patients = for i <- 1..3, do: "#{p}-#{i}"
      contracts!(patients)

      for q <- patients do
        connected(q)
        vital(q, "charge", %{"value" => 900})
      end

      seen = for _ <- 1..3, {q, "lat"} <- Watch.check(), q in patients, do: q
      assert Enum.sort(seen) == patients
    end

    test "one stuck patient is skipped; the round carries on", %{patient: p} do
      prev = Application.get_env(:healer, :contract_watch)
      triage = Application.fetch_env!(:healer, :triage)

      on_exit(fn ->
        Application.put_env(:healer, :contract_watch, prev)
        Application.put_env(:healer, :triage, triage)
      end)

      Application.put_env(:healer, :contract_watch, Keyword.put(prev, :repeat_ms, 0))
      [a, b] = ["#{p}-a", "#{p}-b"]
      contracts!([a, b])

      for q <- [a, b] do
        connected(q)
        vital(q, "charge", %{"value" => 900})
      end

      assert {a, "lat"} in Watch.check()
      # a's breach incident stops answering.
      [{case_pid, _}] =
        Registry.select(Healer.IncidentRegistry, [
          {{{:"$1", :_}, :"$2", :"$3"}, [{:==, :"$1", a}, {:==, :"$3", "healer:contract"}],
           [{{:"$2", :"$3"}}]}
        ])

      Application.put_env(:healer, :triage, Keyword.put(triage, :record_timeout_ms, 100))
      :ok = :sys.suspend(case_pid)

      try do
        sent = Watch.check()
        assert {b, "lat"} in sent
        refute {a, "lat"} in sent
      after
        :sys.resume(case_pid)
      end
    end

    test "a patient whose signal fails doesn't stop the others' breaches, now or later",
         %{patient: p} do
      prev = Application.get_env(:healer, :contract_watch)
      on_exit(fn -> Application.put_env(:healer, :contract_watch, prev) end)
      Application.put_env(:healer, :contract_watch, Keyword.put(prev, :repeat_ms, 0))
      contract!("#{p}-*", [%{name: "hb", absent: "heartbeat", window_ms: 60_000}])

      # A name Signal.new refuses (0x1F) sorts before the other's.
      [bad, good] = ["#{p}-\x1F", "#{p}-a"]
      connected(bad)
      connected(good)

      for _ <- 1..2 do
        sent = Watch.check()
        assert {good, "hb"} in sent
        refute {bad, "hb"} in sent
      end
    end

    test "a patient whose evaluation fails is skipped and logged", %{patient: p} do
      runbooks = Application.get_env(:healer, :runbooks)
      on_exit(fn -> Application.put_env(:healer, :runbooks, runbooks) end)
      contract!(p, [%{name: "lat", vital: "charge", above: 1}])
      connected(p)
      vital(p, "charge", %{"value" => 900})

      # A runbook its evaluation can't read (no patient:).
      Application.put_env(:healer, :runbooks, [%{name: "odd", contract: "lat", exact: true}])
      log = ExUnit.CaptureLog.capture_log(fn -> refute {p, "lat"} in Watch.check() end)
      assert log =~ "contract watch: #{inspect(p)} skipped"

      Application.put_env(:healer, :runbooks, runbooks)
      assert {p, "lat"} in Watch.check()
    end

    test "a round stops at its deadline and the next carries on", %{patient: p} do
      prev = Application.get_env(:healer, :contract_watch)
      on_exit(fn -> Application.put_env(:healer, :contract_watch, prev) end)
      contract!(p, [%{name: "lat", vital: "charge", above: 1}])
      connected(p)
      vital(p, "charge", %{"value" => 900})

      Application.put_env(:healer, :contract_watch, Keyword.put(prev, :round_ms, -1))
      assert Watch.check() == []
      Application.put_env(:healer, :contract_watch, prev)
      assert {p, "lat"} in Watch.check()
    end

    test "nobody but the healer may send a contract/ signal", %{patient: p} do
      for principal <- ["patient:" <> p, "ingest:token-1", "probe:k8s"] do
        assert {:error, {:invalid_signal, :reserved_source}} =
                 Healer.Triage.ingest(
                   signal(p, %{kind: :vital, source: "contract/lat"}),
                   principal
                 )
      end
    end

    test "patients without rules of their own, and past max_patients, are skipped",
         %{patient: p} do
      connected(p)
      {:ok, _} = Healer.Triage.ingest(signal(p, %{kind: :crash}))
      assert Watch.check() |> Enum.filter(&(elem(&1, 0) == p)) == []

      contract!(p, [%{name: "lat", vital: "charge", above: 1}])
      vital(p, "charge", %{"value" => 900})
      prev = Application.get_env(:healer, :contract_watch)
      Application.put_env(:healer, :contract_watch, Keyword.put(prev, :max_patients, 0))
      on_exit(fn -> Application.put_env(:healer, :contract_watch, prev) end)
      assert Watch.check() == []
    end

    test "a failing round is logged and the watch carries on", %{patient: p} do
      contract!(p, [%{name: "lat", vital: "charge", above: 1}])
      connected(p)
      :persistent_term.put({Contracts, :contracts}, :broken)
      assert Watch.check() == []
      send(Process.whereis(Watch), :tick)
      assert Process.alive?(Process.whereis(Watch))
    end
  end

  describe "runbooks for a breach" do
    defp breach_incident(p) do
      [i] = Repo.all(from i in Incident, where: i.patient == ^p and i.source == "contract/lat")
      i
    end

    test "match only a healer breach signal, and only while the runbook's senders breach it",
         %{patient: p} do
      contract!(p, [%{name: "lat", vital: "charge", above: 800}])
      connected(p)
      rb = %{name: "t", patient: p, contract: "lat", steps: [%{remedy: "bump", params: %{}}]}

      # Readings from an ingest token: the watch raises the breach, but a
      # runbook whose senders are the patient's own probe doesn't match.
      vital(p, "charge", %{"value" => 900}, sender: "ingest:token-1")
      Watch.check()
      i = breach_incident(p)
      assert Runbooks.match(i, ["healer:contract"], [rb]) == :none
      ingest_rb = Map.put(rb, :senders, [:ingest])

      assert {:ok, %{name: "t", senders: [:ingest]}} =
               Runbooks.match(i, ["healer:contract"], [ingest_rb])

      # The same incident, without the healer's signal (someone sent a vital
      # named contract/lat): no match.
      assert Runbooks.match(i, ["ingest:token-1"], [ingest_rb]) == :none

      # A learned runbook (exact trigger) for the breach is matched the same way.
      learned = %{
        name: "learned",
        exact: true,
        patient: p,
        kind: "vital",
        source: "contract/lat",
        subject: nil,
        senders: [:ingest],
        steps: [%{remedy: "bump", params: %{}}]
      }

      assert {:ok, %{name: "learned"}} = Runbooks.match(i, ["healer:contract"], [learned])
      other = %{learned | patient: "someone-else"}
      assert Runbooks.match(i, ["healer:contract"], [other]) == :none

      # Healthy again: no match.
      Contracts.put([])
      assert Runbooks.match(i, ["healer:contract"], [ingest_rb]) == :none
    end

    test "a contract runbook that names a namespace is refused at start and never matches",
         %{patient: p} do
      contract!(p, [%{name: "lat", vital: "charge", above: 800}])
      connected(p)
      rb = %{name: "t", patient: p, contract: "lat", senders: [:ingest], steps: []}
      fixed = %{rb | steps: [%{remedy: "bump", params: %{"namespace" => "prod"}}]}
      atom_key = %{rb | steps: [%{remedy: "bump", params: %{namespace: "{{namespace}}"}}]}
      with_ns = Map.put(rb, :namespace, "prod")

      # A breach from readings of any namespace: the rule has no namespace.
      vital(p, "charge", %{"value" => 900, "namespace" => "staging"}, sender: "ingest:token-1")
      Watch.check()
      i = breach_incident(p)
      assert {:ok, _} = Runbooks.match(i, ["healer:contract"], [rb])

      for bad <- [fixed, atom_key, with_ns] do
        assert Runbooks.match(i, ["healer:contract"], [bad]) == :none
        assert {:error, why} = Runbooks.check([rb, bad])
        assert why =~ ~s(runbook "t" treats contract rule "lat")
      end

      assert Runbooks.check([rb]) == :ok
      # An ordinary runbook may still name its namespace.
      assert :ok = Runbooks.check([%{name: "k", kind: "crash", namespace: "prod", steps: []}])
    end
  end

  describe "a heal triggered and verified by the contract" do
    setup %{patient: p} do
      start_supervised!(
        {GRPC.Server.Supervisor,
         servers: [Healer.ProbeLink.Server],
         port: @port,
         start_server: true,
         adapter_opts: [ip: {127, 0, 0, 1}]}
      )

      healing = Application.fetch_env!(:healer, :healing)
      runbooks = Application.get_env(:healer, :runbooks)

      Application.put_env(
        :healer,
        :healing,
        Keyword.merge(healing,
          enabled: true,
          settle_ms: 600,
          grace_ms: 100,
          step_timeout_ms: 3_000
        )
      )

      on_exit(fn ->
        Application.put_env(:healer, :healing, healing)
        Application.put_env(:healer, :runbooks, runbooks)
      end)

      Application.put_env(:healer, :runbooks, [
        %{name: "test/slow", patient: p, contract: "lat", steps: [%{remedy: "bump", params: %{}}]}
      ])

      contract!(p, [%{name: "lat", vital: "t.charge", agg: :p95, above: 100, window_ms: 2_000}])
      {:ok, _} = TestRemedies.start()
      :ok
    end

    # A real probe whose charge latency is 500 ms until the bump remedy has
    # run (`fixes?`), and 5 ms after.
    defp connect(p, fixes?) do
      key_file = Application.fetch_env!(:healer, :signing)[:key_file]

      start_supervised!(
        {HealProbe,
         patient: p,
         healer: "127.0.0.1:#{@port}",
         insecure_loopback: true,
         healer_keys: [Signer.public_file(key_file)],
         remedies: [TestRemedies.Bump],
         flush_ms: 20,
         vitals: [%{name: "t.charge", event: [:contract_test, :charge], unit: :millisecond}],
         vitals_ms: 50}
      )

      eventually(fn -> Registry.lookup(Healer.SessionRegistry, p) != [] end, 5_000)

      start_supervised!(
        {Task,
         fn ->
           Stream.repeatedly(fn ->
             slow = not fixes? or TestRemedies.count() == 0

             :telemetry.execute(
               [:contract_test, :charge],
               %{duration: if(slow, do: 500, else: 5)},
               %{}
             )

             Process.sleep(10)
           end)
           |> Stream.run()
         end}
      )
    end

    defp watch_until(p, states) do
      eventually(
        fn ->
          Watch.check()

          case Healing.treatments(p) do
            [%{state: state} | _] -> state in states
            [] -> false
          end
        end,
        10_000
      )

      hd(Healing.treatments(p))
    end

    test "latency over the contract opens an incident, the runbook runs, the contract keeps it",
         %{patient: p} do
      connect(p, true)
      t = watch_until(p, ["kept", "rolled_back"])
      assert t.state == "kept"
      assert t.runbook == "test/slow"
      assert TestRemedies.count() == 1

      kept = t.id |> IntentLog.for_treatment() |> Enum.find(&(&1.event == "kept"))
      lat = Enum.find(kept.data["rules"], &(&1["rule"] == "lat"))
      assert lat["verdict"] == "healthy" and lat["value"] < 100 and lat["samples"] > 0
    end

    test "a remedy that doesn't fix the latency is rolled back", %{patient: p} do
      connect(p, false)
      t = watch_until(p, ["kept", "rolled_back"])
      assert t.state == "rolled_back"
      not_healthy = t.id |> IntentLog.for_treatment() |> Enum.find(&(&1.event == "not_healthy"))
      assert not_healthy.data["verdict"] == "degraded"
      assert Enum.find(not_healthy.data["rules"], &(&1["rule"] == "lat"))["verdict"] == "degraded"
    end
  end
end
