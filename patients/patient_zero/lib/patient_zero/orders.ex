defmodule PatientZero.Orders.Supervisor do
  @moduledoc """
  Supervises the order worker. It gives up after 3 restarts in 5 seconds.

  It is `:transient` in the application tree: when it gives up it exits with
  `:shutdown` and is *not* restarted. The node stays up and degraded, orders
  pile up, and the healer gets the "OTP gave up" signal it has to act on.
  """
  use Supervisor, restart: :transient

  def start_link(_opts), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    Supervisor.init([PatientZero.Orders.Worker],
      strategy: :one_for_one,
      max_restarts: 3,
      max_seconds: 5
    )
  end
end

defmodule PatientZero.Orders.Worker do
  @moduledoc """
  Takes orders off the head of `PatientZero.OrderQueue` and processes them.
  A poison order raises, and the order stays at the head.

  Emits `[:patient_zero, :order, :processed]` with `%{amount: amount}`.
  """
  use GenServer

  alias PatientZero.OrderQueue

  @poll_ms 50

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    send(self(), :tick)
    {:ok, %{processed: 0}}
  end

  @impl true
  def handle_info(:tick, state) do
    state = drain(state)
    Process.send_after(self(), :tick, @poll_ms)
    {:noreply, state}
  end

  defp drain(state) do
    case OrderQueue.peek() do
      {:ok, order} ->
        process!(order)
        :ok = OrderQueue.ack(order.id)
        drain(%{state | processed: state.processed + 1})

      :empty ->
        state
    end
  end

  defp process!(%{poison: true, id: id}), do: raise("cannot process poison order #{id}")

  defp process!(%{amount: amount}) do
    :telemetry.execute([:patient_zero, :order, :processed], %{amount: amount}, %{})
  end
end
