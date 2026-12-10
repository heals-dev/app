defmodule PatientZero.EventSink do
  @moduledoc """
  Receives analytics events by cast. Each event normally costs nothing;
  the `:mailbox_leak` fault makes each one take 20 ms, so under steady
  traffic the mailbox grows without bound.
  """
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @spec record(term()) :: :ok
  def record(event), do: GenServer.cast(__MODULE__, {:record, event})

  @spec mailbox_len() :: non_neg_integer()
  def mailbox_len do
    case Process.whereis(__MODULE__) do
      nil -> 0
      pid -> pid |> Process.info(:message_queue_len) |> elem(1)
    end
  end

  @impl true
  def init(:ok), do: {:ok, 0}

  @impl true
  def handle_cast({:record, _event}, count) do
    case PatientZero.Faults.sink_delay_ms() do
      0 -> :ok
      ms -> Process.sleep(ms)
    end

    {:noreply, count + 1}
  end
end
