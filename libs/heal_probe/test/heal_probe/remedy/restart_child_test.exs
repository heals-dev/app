defmodule HealProbe.Remedy.RestartChildTest do
  use ExUnit.Case, async: false

  alias HealProbe.Remedy.RestartChild

  @moduletag :capture_log

  defmodule Sup do
    @moduledoc false
    use Supervisor
    def start_link(_), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

    @impl true
    def init(:ok) do
      Supervisor.init(
        [
          %{id: :worker, start: {Agent, :start_link, [fn -> :fresh end]}},
          %{
            id: :transient_sub,
            start: {HealProbe.Remedy.RestartChildTest, :start_fragile, []},
            restart: :transient,
            type: :supervisor
          },
          %{id: :flaky, start: {HealProbe.Remedy.RestartChildTest, :start_flaky, []}},
          %{id: :once, start: {Agent, :start_link, [fn -> :ok end]}, restart: :temporary},
          %{
            id: :slow_stop,
            start: {HealProbe.Remedy.RestartChildTest.SlowStop, :start_link, []},
            shutdown: 5_000
          }
        ],
        strategy: :one_for_one
      )
    end
  end

  # A :simple_one_for_one supervisor, through OTP's own API (Elixir's
  # Supervisor warns that the strategy is deprecated).
  defmodule Sofo do
    @moduledoc false
    @behaviour :supervisor

    @impl true
    def init([]),
      do: {:ok, {%{strategy: :simple_one_for_one}, [%{id: :w, start: {Agent, :start_link, []}}]}}
  end

  # Takes a while to stop, like a listener draining its connections.
  defmodule SlowStop do
    @moduledoc false
    use GenServer
    def start_link, do: GenServer.start_link(__MODULE__, :ok)

    @impl true
    def init(:ok) do
      Process.flag(:trap_exit, true)
      {:ok, :ok}
    end

    @impl true
    def terminate(_reason, _state), do: Process.sleep(300)
  end

  # A subtree that gives up as soon as its only child dies.
  def start_fragile do
    Supervisor.start_link(
      [%{id: :inner, start: {Agent, :start_link, [fn -> :ok end]}}],
      strategy: :one_for_one,
      max_restarts: 0
    )
  end

  # Starts normally (returning extra info), or fails once told to: for good
  # (true) or a number of times.
  def start_flaky do
    case :persistent_term.get({__MODULE__, :fail}, false) do
      true ->
        {:error, :dependency_down}

      n when is_integer(n) and n > 0 ->
        :persistent_term.put({__MODULE__, :fail}, n - 1)
        {:error, :dependency_down}

      _ ->
        {:ok, pid} = Agent.start_link(fn -> :ok end)
        {:ok, pid, :started}
    end
  end

  setup do
    on_exit(fn -> :persistent_term.erase({__MODULE__, :fail}) end)
    start_supervised!(Sup)
    start_supervised!({HealProbe, remedies: [RestartChild]})
    :ok
  end

  test "restarts the child with a fresh process" do
    old = worker_pid()
    Agent.update(old, fn _ -> :dirty end)

    assert {:ok, {:restart_child, nil}} =
             HealProbe.run(:restart_child, %{supervisor: Sup, child: :worker})

    new = worker_pid()
    assert new != old
    assert Agent.get(new, & &1) == :fresh
  end

  test "refuses the probe's own tree and its own processes" do
    remedies = Process.whereis(HealProbe.Remedies)

    for child <- [HealProbe.Executor, HealProbe.Remedies] do
      assert {:error, {:not_allowed, HealProbe.Supervisor}} =
               HealProbe.run(:restart_child, %{supervisor: HealProbe.Supervisor, child: child})
    end

    assert Process.whereis(HealProbe.Remedies) == remedies
  end

  test "refuses a child whose subtree holds the probe" do
    stop_supervised!(HealProbe)

    outer =
      start_supervised!(%{
        id: :outer,
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [[{HealProbe, remedies: [RestartChild]}], [strategy: :one_for_one, name: :outer_sup]]}
      })

    probe = Process.whereis(HealProbe.Supervisor)

    assert {:error, {:not_allowed, :outer_sup, HealProbe}} =
             HealProbe.run(:restart_child, %{supervisor: :outer_sup, child: HealProbe})

    assert Process.whereis(HealProbe.Supervisor) == probe
    assert Process.alive?(outer)
  end

  test "refuses supervisors of other applications" do
    assert {:error, {:not_allowed, :kernel_sup}} =
             HealProbe.run(:restart_child, %{supervisor: :kernel_sup, child: :code_server})

    assert {:error, {:unknown_name, _}} =
             RestartChild.validate(%{
               "supervisor" => "kernel_sup_#{System.unique_integer()}",
               "child" => "x"
             })
  end

  test "with a configured list, only the supervisors on it" do
    Application.put_env(:heal_probe, RestartChild, supervisors: [SomeOtherSup])
    on_exit(fn -> Application.delete_env(:heal_probe, RestartChild) end)

    assert {:error, {:not_allowed, Sup}} =
             HealProbe.run(:restart_child, %{supervisor: Sup, child: :worker})

    Application.put_env(:heal_probe, RestartChild, supervisors: [Sup])
    assert {:ok, _} = HealProbe.run(:restart_child, %{supervisor: Sup, child: :worker})
  end

  test "refuses a temporary child, which could not be started again" do
    assert {:error, {:temporary_child, Sup, :once}} =
             HealProbe.run(:restart_child, %{supervisor: Sup, child: :once})

    assert is_pid(child_pid(:once))
  end

  test "the child is started again even when the remedy is killed while it stops" do
    old = child_pid(:slow_stop)
    remedy = spawn(fn -> HealProbe.run(:restart_child, %{supervisor: Sup, child: :slow_stop}) end)
    Process.sleep(50)
    # As the executor does at its deadline.
    Process.exit(remedy, :kill)

    wait_until(fn -> match?(pid when is_pid(pid) and pid != old, child_pid(:slow_stop)) end)
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the child was not started again")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  test "a stop that fails comes back as an error" do
    assert {:error, {:restart_failed, _}} = RestartChild.apply(%{supervisor: Sup, child: :ghost})
  end

  test "without a running probe nothing is allowed" do
    stop_supervised!(HealProbe)

    assert {:error, {:not_allowed, Sup}} =
             RestartChild.validate(%{supervisor: Sup, child: :worker})
  end

  test "is forward-only" do
    assert {:error, :forward_only} = HealProbe.rollback({:restart_child, nil})
  end

  test "rejects unknown supervisors, children and non-supervisors" do
    assert {:error, {:not_running, NoSuchSup}} =
             HealProbe.run(:restart_child, %{supervisor: NoSuchSup, child: :worker})

    assert {:error, {:unknown_child, Sup, :ghost}} =
             HealProbe.run(:restart_child, %{supervisor: Sup, child: :ghost})

    assert {:error, {:not_a_supervisor, HealProbe.Remedies}} =
             HealProbe.run(:restart_child, %{supervisor: HealProbe.Remedies, child: :x})

    assert {:error, {:invalid_params, %{}}} = HealProbe.run(:restart_child, %{})
  end

  # DynamicSupervisor has no clause for get_childspec: sent one, it would
  # crash and take its children with it. Such supervisors are refused first.
  test "refuses supervisors whose children have no ids, and never crashes them" do
    dyn = start_supervised!({DynamicSupervisor, name: __MODULE__.Dyn, strategy: :one_for_one})
    {:ok, child} = DynamicSupervisor.start_child(dyn, {Agent, fn -> :ok end})
    tasks = start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})
    {:ok, task} = Task.Supervisor.start_child(tasks, fn -> Process.sleep(:infinity) end)

    sofo =
      start_supervised!(%{
        id: :sofo,
        start: {:supervisor, :start_link, [{:local, __MODULE__.Sofo}, __MODULE__.Sofo, []]},
        type: :supervisor
      })

    {:ok, _} = :supervisor.start_child(sofo, [fn -> :ok end])

    for {sup, pid} <- [{__MODULE__.Dyn, dyn}, {__MODULE__.Tasks, tasks}, {__MODULE__.Sofo, sofo}],
        id <- ["undefined", "Elixir.Agent"] do
      assert {:error, {:dynamic_children, ^sup}} =
               RestartChild.validate(%{"supervisor" => Atom.to_string(sup), "child" => id})

      assert Process.alive?(pid)
    end

    assert Process.alive?(child) and Process.alive?(task)

    # The id :undefined is refused whatever the supervisor.
    assert {:error, {:dynamic_children, Sup}} =
             RestartChild.validate(%{supervisor: Sup, child: :undefined})
  end

  test "brings back a transient child that stopped with :shutdown" do
    # This is how a subtree looks after it gave up: gone, and not restarted.
    old = child_pid(:transient_sub)
    ref = Process.monitor(old)
    [{:inner, inner, _, _}] = Supervisor.which_children(old)
    Process.exit(inner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, :shutdown}
    assert child_pid(:transient_sub) == :undefined

    assert {:ok, _} = HealProbe.run(:restart_child, %{supervisor: Sup, child: :transient_sub})
    assert is_pid(child_pid(:transient_sub))
  end

  test "accepts a child whose start returns {:ok, pid, info}" do
    assert {:ok, {:restart_child, nil}} =
             HealProbe.run(:restart_child, %{supervisor: Sup, child: :flaky})
  end

  test "a start that fails once is tried again" do
    :persistent_term.put({__MODULE__, :fail}, 1)

    assert {:ok, {:restart_child, nil}} =
             HealProbe.run(:restart_child, %{supervisor: Sup, child: :flaky})

    assert is_pid(child_pid(:flaky))
  end

  test "a start that fails twice leaves the child down, reported as a partial change" do
    :persistent_term.put({__MODULE__, :fail}, true)

    # Not a plain failure (which tells the healer nothing changed): the
    # executor leaves such a step unanswered, and the healer freezes the patient.
    assert {:error, {:partial, {:restart_failed, :dependency_down}}} =
             HealProbe.run(:restart_child, %{supervisor: Sup, child: :flaky})

    assert child_pid(:flaky) == :undefined
  end

  test "validate keeps only the documented params" do
    assert {:ok, %{supervisor: Sup, child: :worker}} =
             RestartChild.validate(%{supervisor: Sup, child: :worker, extra: :ignored})
  end

  test "describes itself as a forward-only, subtree-wide, level 1 app remedy" do
    assert {:ok, %{domain: :app, level: 1, reversibility: :forward_only, blast_radius: :subtree}} =
             HealCore.Remedy.descriptor(RestartChild)
  end

  defp worker_pid, do: child_pid(:worker)

  defp child_pid(id) do
    {^id, pid, _, _} = Enum.find(Supervisor.which_children(Sup), &match?({^id, _, _, _}, &1))
    pid
  end
end
