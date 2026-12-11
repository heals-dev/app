defmodule HealProbe.LoggerHandlerTest do
  use ExUnit.Case, async: false

  alias HealProbe.{Collector, LoggerHandler}

  @moduletag :capture_log

  defmodule Spy do
    @moduledoc false
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:spy, event})
  end

  defmodule Crasher do
    @moduledoc false
    use GenServer
    def start_link(arg), do: GenServer.start_link(__MODULE__, arg)
    @impl true
    def init(arg), do: {:ok, arg}
    @impl true
    def handle_cast(:crash, _s), do: raise("boom")
  end

  setup do
    test = self()

    start_supervised!(
      {Collector,
       sink: fn s, _ ->
         send(test, {:batch, s})
         :ok
       end,
       flush_ms: 60_000,
       batch_size: 1}
    )

    :ok = :logger.add_handler(:spy, Spy, %{level: :all, config: %{pid: test}})
    on_exit(fn -> :logger.remove_handler(:spy) end)
    :ok
  end

  defp crash_a_child do
    {:ok, sup} = Supervisor.start_link([{Crasher, :secret_start_arg}], strategy: :one_for_one)
    [{_, pid, _, _}] = Supervisor.which_children(sup)
    GenServer.cast(pid, :crash)
    sup
  end

  defp sasl?(%{meta: %{domain: [:otp, :sasl | _]}}), do: true
  defp sasl?(_), do: false

  test "the probe gets supervisor reports; the app's other handlers don't start getting them" do
    before = :logger.get_primary_config()
    {:ok, restore} = LoggerHandler.install("p")

    sup = crash_a_child()

    assert_receive {:batch, [s]}, 1_000
    assert s.kind == :crash

    # The crash itself still reaches other handlers as before; SASL reports don't.
    assert_receive {:spy, %{meta: %{domain: [:otp | _]}}}, 1_000
    Process.sleep(50)
    {:messages, msgs} = Process.info(self(), :messages)

    refute Enum.any?(msgs, fn
             {:spy, e} -> sasl?(e)
             _ -> false
           end)

    Supervisor.stop(sup)
    :ok = LoggerHandler.uninstall(restore)
    assert :logger.get_primary_config() == before
    refute :heal_probe in :logger.get_handler_ids()
  end

  test "with handle_sasl_reports already on, each report reaches the probe once" do
    {:ok, restore} = LoggerHandler.install("p")
    {:ok, %{filters: filters}} = {:ok, :logger.get_primary_config()}
    {fun, cfg} = Keyword.fetch!(filters, :logger_translator)

    :ok =
      :logger.set_primary_config(
        :filters,
        Keyword.put(filters, :logger_translator, {fun, %{cfg | sasl: true}})
      )

    on_exit(fn ->
      {:ok, %{filters: f}} = {:ok, :logger.get_primary_config()}
      :logger.set_primary_config(:filters, Keyword.put(f, :logger_translator, {fun, cfg}))
    end)

    sup = crash_a_child()
    assert_receive {:batch, [%{kind: :crash}]}, 1_000
    refute_receive {:batch, _}, 200

    Supervisor.stop(sup)
    :ok = LoggerHandler.uninstall(restore)
  end
end
