defmodule PatientZero.OrderQueue do
  @moduledoc """
  A durable FIFO of orders, standing in for a message broker. Workers `peek/0`
  the head and `ack/1` it only after processing succeeds, so a message that
  crashes its worker stays at the head: at-least-once delivery, and a crash
  loop when the message is poison.

  Quarantined messages go to a dead-letter list.
  """
  use GenServer

  @type order :: %{id: String.t(), amount: non_neg_integer(), poison: boolean()}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @spec push(order()) :: :ok
  def push(order), do: GenServer.call(__MODULE__, {:push, order})

  @spec peek() :: {:ok, order()} | :empty
  def peek, do: GenServer.call(__MODULE__, :peek)

  @doc "Removes the head if it is still the order with `id`."
  @spec ack(String.t()) :: :ok | {:error, :not_head}
  def ack(id), do: GenServer.call(__MODULE__, {:ack, id})

  @doc "Moves the head to the dead-letter list."
  @spec quarantine_head() :: {:ok, order()} | {:error, :empty}
  def quarantine_head, do: GenServer.call(__MODULE__, :quarantine_head)

  @doc "Takes `order` out of the dead-letter list and puts it back at the head."
  @spec restore(order()) :: :ok | {:error, :not_quarantined}
  def restore(order), do: GenServer.call(__MODULE__, {:restore, order})

  @doc "Drops every poison order (the manual cure for the crash-loop fault)."
  @spec remove_poison() :: non_neg_integer()
  def remove_poison, do: GenServer.call(__MODULE__, :remove_poison)

  @spec depth() :: non_neg_integer()
  def depth, do: GenServer.call(__MODULE__, :depth)

  @spec dead_letters() :: [order()]
  def dead_letters, do: GenServer.call(__MODULE__, :dead_letters)

  @spec poisoned?() :: boolean()
  def poisoned?, do: GenServer.call(__MODULE__, :poisoned?)

  @impl true
  def init(:ok), do: {:ok, %{queue: :queue.new(), dead: []}}

  @impl true
  def handle_call({:push, order}, _from, s),
    do: {:reply, :ok, %{s | queue: :queue.in(order, s.queue)}}

  def handle_call(:peek, _from, s) do
    reply =
      case :queue.peek(s.queue) do
        {:value, order} -> {:ok, order}
        :empty -> :empty
      end

    {:reply, reply, s}
  end

  def handle_call({:ack, id}, _from, s) do
    case :queue.peek(s.queue) do
      {:value, %{id: ^id}} -> {:reply, :ok, %{s | queue: :queue.drop(s.queue)}}
      _ -> {:reply, {:error, :not_head}, s}
    end
  end

  def handle_call(:quarantine_head, _from, s) do
    case :queue.out(s.queue) do
      {{:value, order}, rest} ->
        {:reply, {:ok, order}, %{s | queue: rest, dead: [order | s.dead]}}

      {:empty, _} ->
        {:reply, {:error, :empty}, s}
    end
  end

  def handle_call({:restore, order}, _from, s) do
    if order in s.dead do
      {:reply, :ok, %{s | queue: :queue.in_r(order, s.queue), dead: List.delete(s.dead, order)}}
    else
      {:reply, {:error, :not_quarantined}, s}
    end
  end

  def handle_call(:remove_poison, _from, s) do
    {poison, clean} = s.queue |> :queue.to_list() |> Enum.split_with(& &1.poison)
    {:reply, length(poison), %{s | queue: :queue.from_list(clean)}}
  end

  def handle_call(:depth, _from, s), do: {:reply, :queue.len(s.queue), s}
  def handle_call(:dead_letters, _from, s), do: {:reply, Enum.reverse(s.dead), s}

  def handle_call(:poisoned?, _from, s),
    do: {:reply, Enum.any?(:queue.to_list(s.queue), & &1.poison), s}
end
