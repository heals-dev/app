defmodule Healer.DataCase do
  @moduledoc """
  Tests that touch the database. Incident processes run under the app's
  supervisor, so the sandbox is shared and tests run one at a time.
  """
  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias ExUnit.Assertions

  using do
    quote do
      import Healer.DataCase
      alias Healer.Repo
    end
  end

  setup do
    stop_incidents()
    pid = Sandbox.start_owner!(Healer.Repo, shared: true)

    on_exit(fn ->
      stop_incidents()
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

  defp stop_incidents do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Healer.IncidentSupervisor) do
      DynamicSupervisor.terminate_child(Healer.IncidentSupervisor, pid)
    end
  end

  defp sleep_then(ms, fun) do
    Process.sleep(ms)
    fun.()
  end
end
