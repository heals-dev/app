defmodule Healer.DataCase do
  @moduledoc """
  Tests that touch the database. Incident processes run under the app's
  supervisor, so the sandbox is shared and tests run one at a time.
  """
  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias ExUnit.Assertions
  alias Healer.Approvals.Approvers
  alias Healer.Learning.Library

  using do
    quote do
      import Healer.DataCase
      alias Healer.Repo
    end
  end

  setup do
    stop_incidents()
    pid = Sandbox.start_owner!(Healer.Repo, shared: true)
    # Database runbooks cached by an earlier test are gone with its sandbox.
    Library.invalidate()

    on_exit(fn ->
      stop_incidents()
      Library.invalidate()
      Sandbox.stop_owner(pid)
    end)

    %{patient: "patient-#{System.unique_integer([:positive])}"}
  end

  @doc "A valid signal for `patient`, with overrides."
  def signal(patient, overrides \\ %{}) do
    {:ok, s} =
      Map.merge(
        %{patient: patient, kind: :crash, source: "Elixir.Orders.Worker", severity: :error},
        overrides
      )
      |> HealCore.Signal.new()

    s
  end

  @doc """
  An approver, `roles` as `"glob=role"` strings (default: approve anything),
  with `relays` webhook ids.
  """
  def approver!(id, roles \\ ["*=approve"], relays \\ []) do
    {:ok, a} =
      Approvers.save(id, by: "test", name: id, roles: roles, relays: relays)

    a
  end

  @doc "Polls until `fun` returns truthy, or fails after `timeout` ms."
  def eventually(fun, timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        Assertions.flunk("condition not met in time")

      true ->
        sleep_then(10, fn -> poll(fun, deadline) end)
    end
  end

  # Incident processes and treatment executors outlive the test that started
  # them. Stop them, then let the shared servers finish any work already
  # asked for, before the sandbox owner goes: a query in flight when it does
  # fails in a later test.
  #
  # Each process is suspended before it is stopped: `:sys.suspend/1` returns
  # once the callback it is in has returned, so it never dies holding the
  # sandbox connection. One that did (killed mid-query) would make the
  # ownership proxy shut the connection down ("client ... exited") and every
  # process waiting for it, such as Healer.Healing in a sweep, would exit too.
  defp stop_incidents do
    for sup <- [Healer.IncidentSupervisor, Healer.ExecutorSupervisor],
        {_, pid, _, _} <- DynamicSupervisor.which_children(sup),
        is_pid(pid) do
      quiesce(pid)
      DynamicSupervisor.terminate_child(sup, pid)
    end

    if Process.whereis(Healer.Healing), do: Healer.Healing.sync()

    for name <- [
          Healer.Healing.IntentLog,
          Healer.Healing,
          Healer.Learning.Server,
          Healer.Healing.Contract.Watch
        ],
        pid = Process.whereis(name),
        do: :sys.get_state(pid)
  end

  # Gone already, or stuck past the timeout in a callback: stop it anyway.
  defp quiesce(pid) do
    :sys.suspend(pid, 5_000)
  catch
    :exit, _ -> :ok
  end

  defp sleep_then(ms, fun) do
    Process.sleep(ms)
    fun.()
  end
end
