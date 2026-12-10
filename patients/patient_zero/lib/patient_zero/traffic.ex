defmodule PatientZero.Traffic do
  @moduledoc """
  Steady background load, so faults show up in a running node: every 100 ms
  one order, one payment and 20 events.
  """
  use GenServer

  @tick_ms 100
  @events_per_tick 20

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    Process.send_after(self(), :tick, @tick_ms)
    {:ok, 0}
  end

  @impl true
  def handle_info(:tick, n) do
    amount = rem(n, 90) + 10
    :ok = PatientZero.OrderQueue.push(%{id: "ord_#{n}", amount: amount, poison: false})

    Task.Supervisor.start_child(PatientZero.TaskSupervisor, PatientZero.Payments, :charge, [
      amount
    ])

    for i <- 1..@events_per_tick, do: PatientZero.EventSink.record({:page_view, n, i})
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, n + 1}
  end
end
