defmodule HealProbe.CollectionTest do
  @moduledoc "Real OTP crashes in, signals out, through the probe's own pipeline."
  use ExUnit.Case, async: false

  alias HealCore.Signal

  @moduletag :capture_log

  defmodule Crashy do
    @moduledoc false
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
    def init(:ok), do: {:ok, :ok}
    def handle_cast(:boom, _), do: raise("password=hunter2 should never leave the app")
  end

  defmodule Tree do
    @moduledoc false
    use Supervisor
    def start_link(_), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

    def init(:ok),
      do: Supervisor.init([Crashy], strategy: :one_for_one, max_restarts: 2, max_seconds: 5)
  end

  setup do
    test = self()

    sink = fn signals, dropped ->
      send(test, {:batch, signals, dropped})
      :ok
    end

    start_supervised!({HealProbe, patient: "probe-test", sink: sink, flush_ms: 20})
    :ok
  end

  defp collect(acc \\ []) do
    receive do
      {:batch, signals, _} -> collect(acc ++ signals)
    after
      300 -> acc
    end
  end

  test "crashes become :crash signals and the supervisor giving up becomes :supervisor_gave_up" do
    {:ok, tree} = Tree.start_link([])
    Process.unlink(tree)
    ref = Process.monitor(tree)

    for _ <- 1..3 do
      pid = Process.whereis(Crashy)
      if pid, do: GenServer.cast(pid, :boom)
      Process.sleep(30)
    end

    assert_receive {:DOWN, ^ref, :process, ^tree, :shutdown}, 1_000
    signals = collect()

    crashes = Enum.filter(signals, &(&1.kind == :crash))
    assert length(crashes) >= 3
    assert Enum.all?(crashes, &(&1.source == "Elixir.HealProbe.CollectionTest.Crashy"))
    assert Enum.all?(crashes, &(&1.subject == "Elixir.HealProbe.CollectionTest.Tree"))
    assert Enum.all?(crashes, &(&1.patient == "probe-test" and &1.severity == :error))
    assert hd(crashes).data.reason == "RuntimeError"

    # Every crash of the same child shares one fingerprint: one incident.
    assert crashes |> Enum.map(&Signal.fingerprint/1) |> Enum.uniq() |> length() == 1

    assert [gave_up] = Enum.filter(signals, &(&1.kind == :supervisor_gave_up))
    assert gave_up.source == "Elixir.HealProbe.CollectionTest.Tree"
    assert gave_up.severity == :critical
    assert gave_up.data.last_child == "Elixir.HealProbe.CollectionTest.Crashy"

    # Process state and messages never leave the app; only a short reason does.
    refute inspect(signals) =~ ":ok, :ok"
    assert Enum.all?(signals, &(String.length(&1.data.reason) <= 200))
  end

  test "crashes under unnamed supervisors carry no pid: every instance gives one fingerprint" do
    sups =
      for _ <- 1..2 do
        {:ok, sup} = Supervisor.start_link([{Agent, fn -> 0 end}], strategy: :one_for_one)
        {:ok, dyn} = DynamicSupervisor.start_link(strategy: :one_for_one)
        {:ok, _} = DynamicSupervisor.start_child(dyn, {Agent, fn -> 0 end})
        {sup, dyn}
      end

    for {sup, dyn} <- sups do
      [{_, a, _, _}] = Supervisor.which_children(sup)
      [{_, b, _, _}] = DynamicSupervisor.which_children(dyn)
      Process.exit(a, :boom)
      Process.exit(b, :boom)
    end

    crashes = Enum.filter(collect(), &(&1.kind == :crash))
    assert length(crashes) == 4
    refute inspect(crashes) =~ "PID"
    assert Enum.all?(crashes, &(&1.subject =~ ~r/^Elixir\.[A-Za-z.]+$/))
    # The two Supervisor instances share one fingerprint, the two
    # DynamicSupervisor instances another (or the same).
    assert crashes |> Enum.map(&Signal.fingerprint/1) |> Enum.uniq() |> length() <= 2
  end

  test "the probe leaves logger settings alone, and removes what it added when it stops" do
    {_, cfg} = Keyword.fetch!(:logger.get_primary_config().filters, :logger_translator)
    assert cfg.sasl == false
    assert Keyword.has_key?(:logger.get_primary_config().filters, :heal_probe_sasl)

    stop_supervised!(HealProbe)

    {_, ^cfg} = Keyword.fetch!(:logger.get_primary_config().filters, :logger_translator)
    refute Keyword.has_key?(:logger.get_primary_config().filters, :heal_probe_sasl)
    assert {:error, {:not_found, :heal_probe}} = :logger.get_handler_config(:heal_probe)
  end
end
