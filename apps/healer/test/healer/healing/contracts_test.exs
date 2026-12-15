defmodule Healer.Healing.ContractsTest do
  @moduledoc "Health contracts as data: validation, lookup, and the pure engine."
  use ExUnit.Case, async: true

  alias Healer.Healing.Contract.{Eval, Rule}
  alias Healer.Healing.Contracts

  defp ok!(contracts, file \\ []) do
    {:ok, cs} = Contracts.validate(contracts, file)
    cs
  end

  defp error(contracts, file \\ []) do
    {:error, why} = Contracts.validate(contracts, file)
    why
  end

  defp rule!(r), do: hd(ok!([%{patient: "p", builtin: false, rules: [r]}])).rules |> hd()

  describe "validation" do
    test "every rule type, from config (atoms) and from a file (strings)" do
      [c] =
        ok!([
          %{
            patient: "checkout",
            rules: [
              %{name: "lat", vital: "checkout.charge", agg: :p95, above: 800, window_ms: 120_000},
              %{name: "err", error_rate: "checkout.charge", above: 0.05},
              %{name: "err2", error_rate: %{errors: "e", total: "t"}, at_least: 0.1},
              %{name: "queue", vital: :queue_depth, below: 3, missing: :unknown},
              %{name: "mbox", growth: "mailbox.sink", above: 1000, severity: :critical},
              %{name: "hb", absent: "heartbeat", window_ms: 60_000},
              %{
                name: "panics",
                count: [:crash, "log"],
                source: "payments",
                subject: "x",
                min_severity: :error,
                at_most: 3
              }
            ]
          }
        ])

      assert c.patient == "checkout"

      assert [
               %Rule{name: "failures", builtin: true},
               %Rule{name: "stuck_rollout", builtin: true} | rules
             ] = c.rules

      by = Map.new(rules, &{&1.name, &1})

      assert %Rule{type: :vital, agg: :p95, op: :>, threshold: 800, window_ms: 120_000} =
               by["lat"]

      assert %Rule{type: :error_rate, vital: "checkout.charge", missing: :healthy} = by["err"]
      assert %Rule{vital: {"e", "t"}, op: :>=} = by["err2"]
      assert %Rule{vital: "queue_depth", agg: :last, op: :<, missing: :unknown} = by["queue"]
      assert %Rule{type: :vital, agg: :delta, severity: :critical} = by["mbox"]
      assert %Rule{type: :absent, vital: "heartbeat"} = by["hb"]

      assert %Rule{kinds: ["crash", "log"], min_severity: :error, op: :<=, threshold: 3} =
               by["panics"]

      [f] =
        ok!([], [
          %{
            "patient" => "shop-*",
            "builtin" => false,
            "rules" => [
              %{"name" => "lat", "vital" => "x", "agg" => "p99", "at_least" => 1.5},
              %{"name" => "crashes", "count" => ["crash"]}
            ]
          }
        ])

      assert f.source == :file
      assert [%Rule{agg: :p99, op: :>=}, %Rule{op: :>=, threshold: 1}] = f.rules
    end

    test "a bad contract is refused with where and why" do
      assert error(:nope) =~ "must be a list"
      assert error([:nope]) =~ "config contract 0: must be a map"
      assert error([%{patient: 1}]) =~ "patient must be a glob"
      assert error([%{patient: ""}]) =~ "patient must be a glob"
      assert error([%{patient: "p", extra: 1}]) =~ "unknown key :extra"
      assert error([%{patient: "p", builtin: "yes"}]) =~ "builtin must be true or false"
      assert error([%{patient: "p", rules: :x}]) =~ "rules must be a list"
      assert error([%{patient: "p", builtin: false, rules: []}]) =~ "no rules"

      assert error([%{patient: "p", rules: [%{name: "failures", count: ["crash"]}]}]) =~
               "built-in rule's name"

      assert error([%{patient: "p", rules: [%{name: "stuck_rollout", count: ["crash"]}]}]) =~
               "built-in rule's name"

      assert error([%{patient: "p", rules: [:x]}]) =~ "rule 0: must be a map"
      assert error([%{patient: "p", rules: List.duplicate(%{}, 33)}]) =~ "at most 32 rules"
      assert error(List.duplicate(%{patient: "p"}, 257)) =~ "at most 256 contracts"

      assert error(List.duplicate(%{patient: "p"}, 200), List.duplicate(%{"patient" => "q"}, 57)) =~
               "at most 256"

      two = [%{name: "a", vital: "x", above: 1}, %{name: "a", vital: "y", above: 1}]
      assert error([%{patient: "p", rules: two}]) =~ ~s(rule name "a" used twice)

      bad = fn r -> error([%{patient: "checkout", rules: [r]}]) end
      assert bad.(%{vital: "x", above: 1}) =~ "needs a name"
      assert bad.(%{name: "bad name", vital: "x", above: 1}) =~ "name must be"
      assert bad.(%{name: String.duplicate("a", 65), vital: "x", above: 1}) =~ "name must be"
      assert bad.(%{name: "a"}) =~ "needs one of"
      assert bad.(%{name: "a", vital: "x", absent: "y"}) =~ "more than one of"
      assert bad.(%{name: "a", vital: "x"}) =~ "needs one of above"
      assert bad.(%{name: "a", vital: "x", above: 1, below: 2}) =~ "more than one of above"
      assert bad.(%{name: "a", vital: "x", above: "1"}) =~ "above must be a number"
      assert bad.(%{name: "a", vital: "x", above: 1.0e16}) =~ "above must be a number"
      assert bad.(%{name: "a", vital: "x", above: 1, agg: :median}) =~ "agg must be one of"
      assert bad.(%{name: "a", vital: "x", above: 1, window_ms: 999}) =~ "window_ms must be"
      assert bad.(%{name: "a", vital: "x", above: 1, window_ms: 900_001}) =~ "window_ms must be"
      assert bad.(%{name: "a", vital: "x", above: 1, missing: :maybe}) =~ "missing must be"
      assert bad.(%{name: "a", vital: "x", above: 1, severity: :info}) =~ "severity must be"
      assert bad.(%{name: "a", vital: "", above: 1}) =~ "vital must be a vital name"
      assert bad.(%{name: "a", vital: 7, above: 1}) =~ "vital must be a vital name"
      assert bad.(%{name: "a", vital: "contract/x", above: 1}) =~ "breach signals"
      assert bad.(%{name: "a", vital: "x", subject: 1, above: 1}) =~ "subject must be a string"
      assert bad.(%{name: "a", vital: "x", subject: "", above: 1}) =~ "subject must be at most"
      assert bad.(%{name: "a", growth: "x", agg: :max, above: 1}) =~ "growth is always"
      assert bad.(%{name: "a", error_rate: "x", above: 5}) =~ "fraction from 0 to 1"
      assert bad.(%{name: "a", error_rate: 1, above: 0.1}) =~ "error_rate must be"
      assert bad.(%{name: "a", error_rate: %{errors: "e"}, above: 0.1}) =~ "error_rate.total"
      assert bad.(%{name: "a", error_rate: %{errors: "e", x: 1}, above: 0.1}) =~ "unknown key"
      assert bad.(%{name: "a", absent: "x", above: 1}) =~ "absent takes no comparison"
      assert bad.(%{name: "a", count: []}) =~ "count must be a non-empty list"
      assert bad.(%{name: "a", count: ["boom"]}) =~ ~s(unknown signal kind "boom")
      assert bad.(%{name: "a", count: ["crash"], min_severity: :loud}) =~ "severity must be"
      assert bad.(%{name: "a", count: ["crash"], source: 3}) =~ "source must be a string"
      assert bad.(%{name: "a", adapter: :no_such_module}) =~ "adapter must be a loaded module"
      assert bad.(%{name: "a", adapter: Enum}) =~ "must implement"
      assert bad.(%{name: "a", adapter: __MODULE__.Opa, args: :x}) =~ "args must be a map"
      assert bad.(%{name: "a", absent: "x", senders: []}) =~ "senders must be a non-empty list"
      assert bad.(%{name: "a", absent: "x", senders: "patient"}) =~ "senders must be"
      assert bad.(%{name: "a", absent: "x", senders: List.duplicate(:patient, 9)}) =~ "at most 8"
      assert bad.(%{name: "a", absent: "x", senders: [:anyone]}) =~ "is not patient, probe"
      assert bad.(%{name: "a", absent: "x", senders: ["ingest:"]}) =~ "is not patient, probe"
      assert bad.(%{name: "a", absent: "x", senders: ["healer:contract"]}) =~ "is not patient"
      assert bad.(%{name: "a", absent: "x", senders: [7]}) =~ "senders must name principals"

      assert {:ok, [%{rules: rules}]} =
               Contracts.validate([], [
                 %{
                   "patient" => "p",
                   "rules" => [
                     %{"name" => "a", "absent" => "x", "senders" => ["patient", "ingest:c"]}
                   ]
                 }
               ])

      assert %{senders: [:patient, "ingest:c"]} = Enum.find(rules, &(&1.name == "a"))

      assert error([], [%{"patient" => "p", "rules" => [%{"name" => "a", "adapter" => "Enum"}]}]) =~
               "file contract 0 (\"p\"): rule 0 (\"a\"): adapter rules are config only"
    end

    test "names in the error say which contract and rule" do
      assert error([
               %{patient: "ok"},
               %{patient: "checkout", rules: [%{name: "lat", vital: "x"}]}
             ]) ==
               ~s(config contract 1 \("checkout"\): rule 0 \("lat"\): needs one of above, at_least, below, at_most)
    end

    test "an adapter rule names a module implementing the behaviour" do
      assert %Rule{type: :adapter, adapter: __MODULE__.Opa, args: %{"q" => 1}} =
               rule!(%{name: "opa", adapter: __MODULE__.Opa, args: %{"q" => 1}})
    end

    test "the contracts file: read, bounded, and checked like config", %{} do
      dir = Path.join(System.tmp_dir!(), "contracts-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      good = Path.join(dir, "good.json")
      File.write!(good, ~s([{"patient": "p", "rules": [{"name": "hb", "absent": "heartbeat"}]}]))

      prev =
        {Application.get_env(:healer, :contracts), Application.get_env(:healer, :contracts_file)}

      on_exit(fn ->
        Application.put_env(:healer, :contracts, elem(prev, 0))
        Application.put_env(:healer, :contracts_file, elem(prev, 1))
        Contracts.load()
      end)

      Application.put_env(:healer, :contracts, [])
      Application.put_env(:healer, :contracts_file, good)
      assert :ok = Contracts.load()
      assert [%{patient: "p", source: :file}] = Contracts.all()

      bad = Path.join(dir, "bad.json")
      File.write!(bad, "{not json")
      Application.put_env(:healer, :contracts_file, bad)

      assert_raise ArgumentError,
                   ~r/health contracts: .*bad.json: invalid JSON/,
                   &Contracts.load/0

      Application.put_env(:healer, :contracts_file, Path.join(dir, "missing.json"))
      assert {:error, msg} = Contracts.read()
      assert msg =~ "no such file"

      big = Path.join(dir, "big.json")
      File.write!(big, String.duplicate(" ", 1_048_577))
      Application.put_env(:healer, :contracts_file, big)
      assert {:error, msg} = Contracts.read()
      assert msg =~ "larger than"

      Application.put_env(:healer, :contracts_file, 7)
      assert {:error, "contracts_file must be a path" <> _} = Contracts.read()
    end
  end

  defmodule Opa do
    @moduledoc false
    @behaviour Healer.Healing.Contract.Adapter
    @impl true
    def evaluate(_args, _ctx), do: {:ok, :healthy, %{}}
  end

  describe "lookup" do
    test "the first contract whose glob covers the patient; else the built-in one" do
      cs =
        ok!([
          %{patient: "shop-*", rules: [%{name: "a", vital: "x", above: 1}]},
          %{patient: "payments/*", rules: [%{name: "b", vital: "x", above: 1}]},
          %{patient: "*", builtin: false, rules: [%{name: "c", vital: "x", above: 1}]}
        ])

      names = fn p -> Enum.map(Contracts.for_patient(p, cs).rules, & &1.name) end
      assert names.("shop-eu") == ["failures", "stuck_rollout", "a"]
      assert names.("payments") == ["failures", "stuck_rollout", "b"]
      assert names.("payments/eu") == ["failures", "stuck_rollout", "b"]
      assert names.("other") == ["c"]
      assert Contracts.for_patient("x", []) == Contracts.default()
      assert [%Rule{name: "failures"}, %Rule{name: "stuck_rollout"}] = Contracts.default().rules
    end

    test "globs without regular expressions" do
      m = &Contracts.glob_matches?/2
      assert m.("checkout", "checkout")
      refute m.("checkout", "checkout2")
      assert m.("*", "anything")
      assert m.("a*c", "abbbc")
      assert m.("a*c", "ac")
      refute m.("a*c", "abd")
      assert m.("*-eu-*", "shop-eu-1")
      refute m.("*-eu-*", "shop-us-1")
      assert m.("a**b", "ab")
      # Regex characters are plain characters here.
      assert m.("a.c", "a.c")
      refute m.("a.c", "abc")
      assert m.("svc/*", "svc")
    end

    test "describe" do
      assert Rule.describe(Contracts.builtin()) == "count(crash|supervisor_gave_up) >= 1"

      assert Rule.describe(%Rule{
               name: "x",
               type: :count,
               kinds: ["log"],
               source: "s",
               min_severity: :error,
               op: :>=,
               threshold: 2
             }) == "count(log, source: s, min_severity: error) >= 2"

      assert Rule.describe(rule!(%{name: "a", vital: "v", agg: :p95, above: 1})) == "p95(v) > 1"

      assert Rule.describe(rule!(%{name: "a", error_rate: "v", above: 0.1})) ==
               "error_rate(v) > 0.1"

      assert Rule.describe(
               rule!(%{name: "a", error_rate: %{errors: "e", total: "t"}, above: 0.1})
             ) ==
               "error_rate(e/t) > 0.1"

      assert Rule.describe(rule!(%{name: "a", absent: "hb"})) == "absent(hb)"
      assert Rule.describe(rule!(%{name: "a", adapter: Opa})) == "adapter(#{inspect(Opa)})"
    end
  end

  describe "the engine" do
    defp vital(agg, op \\ :above, t \\ 100),
      do: rule!(Map.put(%{name: "v", vital: "x", agg: agg}, op, t))

    test "aggregations over values" do
      data = Enum.map([10, 30, 20, 400], &%{"value" => &1})
      value = fn agg -> Eval.rule(vital(agg), data).value end
      assert value.(:last) == 400
      assert value.(:min) == 10
      assert value.(:max) == 400
      assert value.(:avg) == 115.0
      assert value.(:sum) == 460
      assert value.(:count) == 4
      assert value.(:delta) == 390
      assert value.(:p50) == 20
      assert value.(:p90) == 400
      assert value.(:p95) == 400
      assert value.(:p99) == 400
      assert value.(:increase) == 460

      assert %{verdict: :degraded, value: 400, op: :>, threshold: 100, samples: 4} =
               Eval.rule(vital(:p95), data)

      assert %{verdict: :healthy} = Eval.rule(vital(:p50), data)
      assert %{verdict: :degraded} = Eval.rule(vital(:min, :below, 20), data)
      assert %{verdict: :degraded} = Eval.rule(vital(:min, :at_most, 10), data)
      assert %{verdict: :degraded} = Eval.rule(vital(:max, :at_least, 400), data)
    end

    test "an empty window is the rule's missing, or what the caller requires" do
      assert %{verdict: :healthy, missing: true, samples: 0} = Eval.rule(vital(:p95), [])
      assert %{verdict: :unknown} = Eval.rule(vital(:p95), [], missing: :unknown)

      unknown = rule!(%{name: "v", vital: "x", above: 1, missing: :degraded})
      assert %{verdict: :degraded} = Eval.rule(unknown, [%{"other" => 1}])
      assert %{verdict: :healthy, missing: true} = Eval.rule(vital(:increase), [%{"count" => 1}])
    end

    test "peer values are numbers within bounds, or ignored" do
      data = [
        %{"value" => "900"},
        %{"value" => 1.0e16},
        %{"value" => nil},
        %{"value" => [1]},
        %{"value" => 5},
        :not_a_map
      ]

      assert %{value: 5, samples: 1} = Eval.rule(vital(:max), data)
    end

    test "percentiles from histograms: merged, interpolated, mismatched bounds left out" do
      h = fn buckets -> %{"bounds" => [100, 200, 400], "buckets" => buckets} end
      # 10 events: 5 under 100, 3 in (100,200], 2 in (200,400].
      data = [h.([3, 2, 0, 0]), h.([2, 1, 2, 0]), %{"bounds" => [1], "buckets" => [5, 5]}]
      e = Eval.rule(vital(:p95), data)
      assert e.events == 10
      assert e.mismatched == 1
      # rank 9.5: in the third bucket (8 below, 2 in it): 200 + 200 * 1.5 / 2
      assert e.value == 350.0
      assert Eval.rule(vital(:p50), data).value == 100.0

      # The open last bucket gives its lower bound.
      assert Eval.rule(vital(:p99), [h.([0, 0, 0, 4])]).value == 400
      # Negative first bound: the first bucket starts there.
      neg = %{"bounds" => [-10, 0], "buckets" => [2, 0, 0]}
      assert Eval.rule(vital(:p50), [neg]).value == -10.0
      # No events in the histograms: missing.
      assert %{missing: true} = Eval.rule(vital(:p95), [h.([0, 0, 0, 0])])

      # Bad histograms are not histograms.
      for bad <- [
            %{"bounds" => [2, 1], "buckets" => [1, 1, 1]},
            %{"bounds" => [1], "buckets" => [1]},
            %{"bounds" => [1], "buckets" => [-1, 2]},
            %{"bounds" => Enum.to_list(1..65), "buckets" => List.duplicate(1, 66)},
            %{"bounds" => "x", "buckets" => [1]}
          ] do
        assert %{missing: true} = Eval.rule(vital(:p95), [bad])
      end
    end

    test "cumulative histograms: the increase per series" do
      c = fn series, buckets ->
        %{"bounds" => [10], "buckets" => buckets, "cumulative" => true, "series" => series}
      end

      data = [
        c.("a", [10, 0]),
        c.("a", [10, 4]),
        c.("b", [5, 5]),
        c.("c", [3, 3]),
        c.("c", [1, 9])
      ]

      # a: +0, +4; b: one reading, left out; c: reset, so its last.
      e = Eval.rule(vital(:p50), data)
      assert e.events == 14
      assert %{missing: true} = Eval.rule(vital(:p50), [c.("a", [1, 1])])
    end

    test "counters: per-interval readings are summed, cumulative ones increase per series" do
      inc = vital(:increase, :above, 10)

      cum = fn s, v -> %{"value" => v, "cumulative" => true, "series" => s} end
      data = [cum.("a", 100), cum.("b", 5), cum.("a", 104), cum.("b", 2), cum.("a", 110)]
      # a: +4 +6; b: reset to 2, counts 2.
      assert %{value: 12, verdict: :degraded} = Eval.rule(inc, data)
      assert %{value: 7} = Eval.rule(inc, [%{"value" => 3}, %{"value" => 4}])
      assert %{value: 0} = Eval.rule(inc, [cum.(nil, 5), cum.(nil, 5)])
      assert %{value: 0} = Eval.rule(inc, [cum.(String.duplicate("s", 65), 5), cum.(nil, 5)])

      # One cumulative reading per series says nothing about an increase:
      # missing, not a healthy 0.
      assert %{missing: true} = Eval.rule(inc, [cum.(nil, 5)])
      assert %{missing: true} = Eval.rule(inc, [cum.("a", 5), cum.("b", 7)])

      assert %{verdict: :unknown, missing: true} =
               Eval.rule(inc, [cum.("a", 5)], missing: :unknown)
    end

    test "count: an empty window is missing, unless 0 is what the rule looks for" do
      above = vital(:count, :above, 3)
      assert %{verdict: :unknown, missing: true} = Eval.rule(above, [], missing: :unknown)

      assert %{verdict: :degraded, missing: true} =
               Eval.rule(
                 rule!(%{name: "v", vital: "x", agg: :count, above: 3, missing: :degraded}),
                 []
               )

      assert %{verdict: :healthy, missing: true} = Eval.rule(above, [])
      assert %{verdict: :degraded, value: 0} = Eval.rule(vital(:count, :below, 1), [])

      assert %{verdict: :healthy, value: 4} =
               Eval.rule(
                 vital(:count, :below, 1),
                 [%{"value" => 1}] |> List.duplicate(4) |> List.flatten()
               )
    end

    test "error rates" do
      single = rule!(%{name: "e", error_rate: "x", above: 0.05})

      data = [
        %{"count" => 10, "errors" => 0},
        %{"count" => 10, "errors" => 2},
        %{"value" => 3},
        %{"count" => -1, "errors" => 0}
      ]

      assert %{verdict: :degraded, value: 0.1, errors: 2, total: 20, samples: 2} =
               Eval.rule(single, data)

      assert %{verdict: :healthy, missing: true} =
               Eval.rule(single, [%{"count" => 0, "errors" => 0}])

      pair = rule!(%{name: "e", error_rate: %{errors: "e", total: "t"}, at_least: 0.5})
      cum = fn v -> %{"value" => v, "cumulative" => true} end

      assert %{verdict: :degraded, value: 0.5} =
               Eval.rule(pair, {[cum.(10), cum.(15)], [cum.(100), cum.(110)]})

      assert %{verdict: :healthy, missing: true} = Eval.rule(pair, {[], []})
    end

    test "counts and absences" do
      count = rule!(%{name: "c", count: ["crash"], at_least: 2})
      assert %{verdict: :healthy, value: 1} = Eval.rule(count, 1)
      assert %{verdict: :degraded, value: 2} = Eval.rule(count, 2)
      hb = rule!(%{name: "hb", absent: "heartbeat"})
      assert %{verdict: :degraded, samples: 0} = Eval.rule(hb, 0)
      assert %{verdict: :healthy} = Eval.rule(hb, 1)
    end

    test "combining: a known failure outweighs a rule that can't tell" do
      e = &%{rule: "r", verdict: &1}
      assert Eval.combine([]) == :healthy
      assert Eval.combine([e.(:healthy), e.(:unknown)]) == :unknown
      assert Eval.combine([e.(:unknown), e.(:degraded)]) == :degraded
      assert Eval.combine([e.(:healthy)]) == :healthy
    end
  end
end
