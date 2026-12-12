defmodule HealProbe.VitalsTest do
  @moduledoc "Vital readings: telemetry summaries, polled numbers, mailbox lengths."
  use ExUnit.Case, async: false

  alias HealProbe.Vitals

  @moduletag :capture_log

  defp start(vitals, extra \\ []) do
    test = self()

    sink = fn signals, _dropped ->
      send(test, {:batch, signals})
      :ok
    end

    start_supervised!(
      {HealProbe,
       Keyword.merge(
         [patient: "vitals-test", sink: sink, flush_ms: 10, vitals: vitals, vitals_ms: nil],
         extra
       )}
    )
  end

  defp readings(acc \\ []) do
    receive do
      {:batch, signals} -> readings(acc ++ signals)
    after
      150 -> acc
    end
  end

  defp emit(ms, meta \\ %{}),
    do:
      :telemetry.execute(
        [:vt, :charge],
        %{duration: System.convert_time_unit(ms * 1000, :microsecond, :native)},
        meta
      )

  test "an event vital sends count, errors, mean and a histogram per interval" do
    start([
      %{
        name: "charge",
        event: [:vt, :charge],
        measurement: :duration,
        unit: :native,
        error: fn _m, md -> match?(%{result: :timeout}, md) end,
        bounds: [10, 100, 1000]
      }
    ])

    emit(5)
    emit(50)
    emit(300, %{result: :timeout})
    emit(2000, %{result: :timeout})
    :ok = Vitals.report()

    assert [%{kind: :vital, source: "charge", severity: :info, data: data}] = readings()
    assert data["count"] == 4
    assert data["errors"] == 2
    assert data["buckets"] == [1, 1, 1, 1]
    assert data["bounds"] == [10, 100, 1000]
    assert data["unit"] == "ms"
    assert_in_delta data["value"], (5 + 50 + 300 + 2000) / 4, 0.01

    # Counters were taken: an interval without events sends nothing.
    :ok = Vitals.report()
    assert readings() == []

    emit(1)
    :ok = Vitals.report()
    assert [%{data: %{"count" => 1, "errors" => 0, "buckets" => [1, 0, 0, 0]}}] = readings()
  end

  test "other units, a missing measurement and a failing error function" do
    start([
      %{name: "us", event: [:vt, :us], measurement: :t, unit: :microsecond, bounds: [1]},
      %{name: "s", event: [:vt, :s], measurement: :t, unit: :second},
      %{name: "raw", event: [:vt, :raw], measurement: :t, error: &failing_error/2}
    ])

    :telemetry.execute([:vt, :us], %{t: 500}, %{})
    :telemetry.execute([:vt, :s], %{t: 2}, %{})
    :telemetry.execute([:vt, :raw], %{t: 7}, %{})
    :telemetry.execute([:vt, :raw], %{other: 1}, %{})

    # An error function that raises, exits or throws: the event counts
    # nothing (not a success), and the handler stays attached.
    for how <- [:raise, :exit, :throw], do: :telemetry.execute([:vt, :raw], %{t: 9}, %{fail: how})

    :ok = Vitals.report()

    by = Map.new(readings(), &{&1.source, &1.data})
    assert by["us"]["value"] == 0.5
    assert by["s"]["value"] == 2000.0
    # The failing error function counted nothing, but the handler stayed.
    assert by["raw"]["count"] == 1
    assert by["raw"]["value"] == 7.0
    refute Map.has_key?(by["raw"], "unit")
    assert Enum.any?(:telemetry.list_handlers([:vt, :raw]), &(&1.id == {Vitals, "raw"}))
  end

  defp failing_error(_m, %{fail: :raise}), do: raise("boom")
  defp failing_error(_m, %{fail: :exit}), do: exit(:timeout)
  defp failing_error(_m, %{fail: :throw}), do: throw(:boom)
  defp failing_error(_m, _md), do: false

  test "an oversized measurement is dropped; the interval's other readings go out" do
    start([%{name: "raw", event: [:vt, :raw], measurement: :t}])

    :telemetry.execute([:vt, :raw], %{t: 7}, %{})
    :telemetry.execute([:vt, :raw], %{t: 10 ** 400}, %{})
    :telemetry.execute([:vt, :raw], %{t: -(10 ** 400)}, %{})
    :ok = Vitals.report()

    assert [%{source: "raw", data: %{"count" => 1, "value" => 7.0}}] = readings()
  end

  test "polled numbers and mailbox lengths; anything else is skipped" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    :sys.suspend(agent)
    for _ <- 1..3, do: send(agent, :hello)

    start([
      %{name: "depth", poll: fn -> 42 end},
      %{name: "words", poll: fn -> "not a number" end},
      %{name: "slow", poll: fn -> Process.sleep(5_000) end},
      %{name: "mailbox", mailbox: agent},
      %{name: "gone", mailbox: :no_such_process}
    ])

    :ok = Vitals.report()
    by = Map.new(readings(), &{&1.source, &1.data})
    assert by["depth"] == %{"value" => 42}
    assert by["mailbox"]["value"] >= 3
    refute Map.has_key?(by, "words")
    refute Map.has_key?(by, "slow")
    refute Map.has_key?(by, "gone")
  end

  test "readings go out on their own every vitals_ms" do
    start([%{name: "tick", poll: fn -> 1 end}], vitals_ms: 20)
    assert_receive {:batch, [%{source: "tick"} | _]}, 1_000
  end

  test "bad vitals are refused" do
    assert {:error, _} = Vitals.validate([%{name: "", poll: fn -> 1 end}])
    assert {:error, _} = Vitals.validate([%{name: "x"}])
    assert {:error, _} = Vitals.validate([%{name: "a\x1Fb", poll: fn -> 1 end}])
    assert {:error, _} = Vitals.validate([%{name: "x", event: [:a], bounds: [2, 1]}])
    assert {:error, _} = Vitals.validate([%{name: "x", event: [:a], bounds: []}])
    assert {:error, _} = Vitals.validate([%{name: "x", event: [:a], bounds: [:a]}])

    assert {:error, "vital names must be unique"} =
             Vitals.validate([%{name: "x", poll: fn -> 1 end}, %{name: "x", poll: fn -> 2 end}])

    assert {:error, _} = Vitals.validate(:nope)
    assert {:error, _} = Vitals.validate([:nope])
    assert :ok = Vitals.validate([%{name: "x", event: [:a], bounds: [1, 2]}])

    Process.flag(:trap_exit, true)

    assert {:error, {:invalid_vitals, _}} =
             Vitals.start_link(patient: "p", vitals: [%{name: "x"}])
  end
end
