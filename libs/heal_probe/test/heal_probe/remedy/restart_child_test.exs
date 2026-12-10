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
          %{id: :flaky, start: {HealProbe.Remedy.RestartChildTest, :start_flaky, []}}
        ],
        strategy: :one_for_one
      )
    end
  end

  # A subtree that gives up as soon as its only child dies.
  def start_fragile do
    Supervisor.start_link(
      [%{id: :inner, start: {Agent, :start_link, [fn -> :ok end]}}],
      strategy: :one_for_one,
      max_restarts: 0
    )
  end

  # Starts normally (returning extra info), or fails once told to.
  def start_flaky do
    if :persistent_term.get({__MODULE__, :fail}, false) do
      {:error, :dependency_down}
    else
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

  test "a restart that fails comes back as an error, and the child is left down" do
    :persistent_term.put({__MODULE__, :fail}, true)

    assert {:error, {:restart_failed, :dependency_down}} =
             HealProbe.run(:restart_child, %{supervisor: Sup, child: :flaky})

    # Visible to the healer as a failed treatment: it must escalate, not retry blindly.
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
