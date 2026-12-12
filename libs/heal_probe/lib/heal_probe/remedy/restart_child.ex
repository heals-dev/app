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

  Which supervisors it may touch:

    * only one that belongs to the same OTP application as the probe (the
      patient's own), never one of OTP's or a library's;
    * never the probe's own tree (`HealProbe.Supervisor` and below), nor a
      child whose subtree holds the probe: restarting it would reset the
      probe's rate limit and undo data;
    * when the application configures a list, only those:
      `config :heal_probe, HealProbe.Remedy.RestartChild, supervisors: [MyApp.Sup]`;
    * never a `:temporary` child: its spec goes with it, so it could not be
      started again;
    * never a supervisor whose children have no ids (`DynamicSupervisor`,
      `Task.Supervisor`, a `:simple_one_for_one` one), nor the child id
      `:undefined`: such a supervisor has no spec to restart a child from,
      and `DynamicSupervisor` does not handle the call that asks for one
      (it would crash, taking its children with it).

  The stop and the start run in a process of their own, which the
  executor's deadline does not kill: a child whose shutdown outlasts the
  deadline is still started again once it has stopped.

  A start that fails is tried once more. If that fails too the child is left
  stopped, and the remedy returns `{:error, {:partial, {:restart_failed,
  reason}}}`: the executor does not answer such a step, so the healer ends
  the treatment interrupted and freezes the patient until a person looks,
  rather than recording it as rolled back.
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
         :ok <- allowed(sup, pid),
         {:ok, child_pid} <- find_child(pid, sup, child),
         :ok <- not_holding_probe(sup, child, child_pid),
         :ok <- restartable(pid, sup, child) do
      {:ok, Map.take(params, [:supervisor, :child])}
    else
      nil -> {:error, {:not_running, sup}}
      {:error, _} = error -> error
    end
  end

  def validate(params), do: {:error, {:invalid_params, params}}

  @impl true
  def apply(%{supervisor: sup, child: child}) do
    # Not linked: killed at the executor's deadline, this process must not
    # take the pair with it, or the child would stay stopped for good.
    caller = self()
    tag = make_ref()
    {pid, mon} = spawn_monitor(fn -> send(caller, {tag, restart(sup, child)}) end)

    receive do
      {^tag, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, :process, ^pid, reason} ->
        {:error, {:restart_failed, reason}}
    end
  end

  # Once the child is stopped, a start that fails is tried once more; if it
  # fails again the child stays down, which is a change: the result is
  # {:error, {:partial, _}}, which the executor doesn't answer, so the healer
  # ends the treatment interrupted and freezes the patient, never closing it
  # as rolled back.
  defp restart(sup, child) do
    :ok = Supervisor.terminate_child(sup, child)

    with {:error, _first} <- start(sup, child),
         {:error, reason} <- start(sup, child),
         do: {:error, {:partial, {:restart_failed, reason}}}
  end

  defp start(sup, child) do
    case Supervisor.restart_child(sup, child) do
      {:ok, _pid} -> {:ok, nil}
      {:ok, _pid, _info} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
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

  # Dynamic children (all of a DynamicSupervisor's, Task.Supervisor's or
  # :simple_one_for_one supervisor's) have the id :undefined and no spec by
  # id; DynamicSupervisor crashes on get_childspec. Refused here, before it
  # is ever sent.
  defp find_child(_sup_pid, sup, :undefined), do: {:error, {:dynamic_children, sup}}

  defp find_child(sup_pid, sup, child) do
    children = Supervisor.which_children(sup_pid)

    cond do
      Enum.any?(children, &match?({:undefined, _, _, _}, &1)) ->
        {:error, {:dynamic_children, sup}}

      found = Enum.find(children, &match?({^child, _, _, _}, &1)) ->
        {:ok, elem(found, 1)}

      true ->
        {:error, {:unknown_child, sup, child}}
    end
  end

  # Only the patient's own supervisors: the probe's application, and the
  # configured list when there is one. Never the probe's own tree.
  defp allowed(sup, pid) do
    probe = probe()
    listed = Keyword.get(Application.get_env(:heal_probe, __MODULE__, []), :supervisors)

    cond do
      probe == nil ->
        {:error, {:not_allowed, sup}}

      pid == probe or probe in ancestors(pid) ->
        {:error, {:not_allowed, sup}}

      :application.get_application(pid) != :application.get_application(probe) ->
        {:error, {:not_allowed, sup}}

      listed != nil and sup not in listed ->
        {:error, {:not_allowed, sup}}

      true ->
        :ok
    end
  end

  # A child whose subtree holds the probe (the probe itself, or a supervisor
  # above it) can't be restarted by a treatment.
  defp not_holding_probe(sup, child, child_pid) when is_pid(child_pid) do
    probe = probe()

    if child_pid == probe or child_pid in ancestors(probe),
      do: {:error, {:not_allowed, sup, child}},
      else: :ok
  end

  defp not_holding_probe(_sup, _child, _not_running), do: :ok

  # The root of the probe's tree: its supervisor, or the remedy registry
  # when that runs on its own.
  defp probe, do: Process.whereis(HealProbe.Supervisor) || Process.whereis(HealProbe.Remedies)

  # A temporary child's spec is deleted when it is stopped, so it could
  # never be started again.
  defp restartable(pid, sup, child) do
    case :supervisor.get_childspec(pid, child) do
      {:ok, %{restart: :temporary}} -> {:error, {:temporary_child, sup, child}}
      {:ok, _} -> :ok
      {:error, _} -> {:error, {:unknown_child, sup, child}}
    end
  end

  # The supervisors above a process, as pids: proc_lib keeps them, by name
  # or pid, in its "$ancestors".
  defp ancestors(pid) do
    {:dictionary, dict} = Process.info(pid, :dictionary) || {:dictionary, []}

    dict
    |> Keyword.get(:"$ancestors", [])
    |> Enum.map(fn
      name when is_atom(name) -> Process.whereis(name)
      p -> p
    end)
  end
end
