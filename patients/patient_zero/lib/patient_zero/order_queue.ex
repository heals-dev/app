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

  @doc "Starts the queue. `:name` defaults to `#{inspect(__MODULE__)}` (tests start their own)."
  def start_link(opts) do
    GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec push(GenServer.server(), order()) :: :ok
  def push(server \\ __MODULE__, order), do: GenServer.call(server, {:push, order})

  @spec peek(GenServer.server()) :: {:ok, order()} | :empty
  def peek(server \\ __MODULE__), do: GenServer.call(server, :peek)

  @doc "Removes the head if it is still the order with `id`."
  @spec ack(GenServer.server(), String.t()) :: :ok | {:error, :not_head}
  def ack(server \\ __MODULE__, id), do: GenServer.call(server, {:ack, id})

  @doc "Moves the head to the dead-letter list."
  @spec quarantine_head(GenServer.server()) :: {:ok, order()} | {:error, :empty}
  def quarantine_head(server \\ __MODULE__), do: GenServer.call(server, :quarantine_head)

  @doc "Takes `order` out of the dead-letter list and puts it back at the head."
  @spec restore(GenServer.server(), order()) :: :ok | {:error, :not_quarantined}
  def restore(server \\ __MODULE__, order), do: GenServer.call(server, {:restore, order})

  @doc "Drops every poison order (the manual cure for the crash-loop fault)."
  @spec remove_poison(GenServer.server()) :: non_neg_integer()
  def remove_poison(server \\ __MODULE__), do: GenServer.call(server, :remove_poison)

  @spec depth(GenServer.server()) :: non_neg_integer()
  def depth(server \\ __MODULE__), do: GenServer.call(server, :depth)

  @spec dead_letters(GenServer.server()) :: [order()]
  def dead_letters(server \\ __MODULE__), do: GenServer.call(server, :dead_letters)

  @spec poisoned?(GenServer.server()) :: boolean()
  def poisoned?(server \\ __MODULE__), do: GenServer.call(server, :poisoned?)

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
