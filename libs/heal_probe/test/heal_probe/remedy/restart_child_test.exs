defmodule HealProbe.Remedy.RestartChildTest do
  use ExUnit.Case, async: false

  alias HealProbe.Remedy.RestartChild

  defmodule Sup do
    @moduledoc false
    use Supervisor
    def start_link(_), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

    @impl true
    def init(:ok) do
      Supervisor.init([%{id: :worker, start: {Agent, :start_link, [fn -> :fresh end]}}],
        strategy: :one_for_one
      )
    end
  end

  setup do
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

  defp worker_pid do
    [{:worker, pid, _, _}] = Supervisor.which_children(Sup)
    pid
  end
end
