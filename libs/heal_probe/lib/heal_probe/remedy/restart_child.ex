defmodule HealProbe.Remedy.RestartChild do
  @moduledoc """
  Restarts one child of a named supervisor: terminates it if it is running,
  then starts it again from its child spec.

  This also brings back a `:transient` child that stopped because its own
  subtree gave up (it exited with `:shutdown` and was not restarted).

  A restart can't be undone, because the old process state is gone, so this
  remedy is `:forward_only`, with a blast radius of one subtree.

  Params: `%{supervisor: registered_name, child: child_id}`. From the healer
  they arrive as JSON, `%{"supervisor" => "Elixir.MyApp.Sup", "child" =>
  "Elixir.MyApp.Worker"}`: names are matched against existing atoms only, so a
  treatment can never create one.
  """
  @behaviour HealCore.Remedy

  @impl true
  def describe do
    %{
      name: :restart_child,
      domain: :app,
      level: 1,
      reversibility: :forward_only,
      blast_radius: :subtree,
      description: "Restart one child of a named supervisor from its child spec."
    }
  end

  @impl true
  def validate(%{"supervisor" => sup, "child" => child})
      when is_binary(sup) and is_binary(child) do
    with {:ok, sup} <- existing(sup), {:ok, child} <- existing(child) do
      validate(%{supervisor: sup, child: child})
    end
  end

  def validate(%{supervisor: sup, child: child} = params) when is_atom(sup) do
    with pid when is_pid(pid) <- Process.whereis(sup),
         true <- supervisor?(pid) || {:error, {:not_a_supervisor, sup}},
         true <- has_child?(pid, child) || {:error, {:unknown_child, sup, child}} do
      {:ok, Map.take(params, [:supervisor, :child])}
    else
      nil -> {:error, {:not_running, sup}}
      {:error, _} = error -> error
    end
  end

  def validate(params), do: {:error, {:invalid_params, params}}

  @impl true
  def apply(%{supervisor: sup, child: child}) do
    :ok = Supervisor.terminate_child(sup, child)

    case Supervisor.restart_child(sup, child) do
      {:ok, _pid} -> {:ok, nil}
      {:ok, _pid, _info} -> {:ok, nil}
      {:error, reason} -> {:error, {:restart_failed, reason}}
    end
  end

  @impl true
  def rollback(_undo), do: {:error, :forward_only}

  defp existing(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> {:error, {:unknown_name, name}}
  end

  # Checked before any call to the process: sending a supervisor call to a
  # process that isn't a supervisor could crash it.
  defp supervisor?(pid), do: match?({:supervisor, _, _}, :proc_lib.initial_call(pid))

  defp has_child?(sup, child) do
    sup |> Supervisor.which_children() |> Enum.any?(fn {id, _, _, _} -> id == child end)
  end
end
