defmodule Healer.Ingest.Throttle do
  @moduledoc """
  Failed bearer-token attempts on HTTP ingest, per remote address: past
  #{10} failures in a minute, further wrong tokens from the address get `429`
  until the minute is up (a valid token still gets through: see
  `Healer.Ingest.Router.authorize/2`). The table is bounded
  (#{10_000} addresses): when full, it is cleared, which only ever lets an
  attacker start counting again, never in.

  It also holds the senders' token buckets (`take/4`): HTTP ingest's, and the
  probe link's signal rate, which every session of a sender shares.
  """
  use GenServer

  @table __MODULE__
  @buckets Module.concat(__MODULE__, Buckets)
  @max_failures 10
  @window_ms 60_000
  @max_entries 10_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Whether this address has used up its failed attempts for now."
  @spec blocked?(term()) :: boolean()
  def blocked?(peer) do
    now = now()

    case :ets.lookup(@table, peer) do
      [{^peer, count, since}] when now - since < @window_ms -> count >= @max_failures
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc "Records a failed attempt from this address."
  @spec failed(term()) :: :ok
  def failed(peer) do
    now = now()
    if :ets.info(@table, :size) >= @max_entries, do: :ets.delete_all_objects(@table)

    case :ets.lookup(@table, peer) do
      [{^peer, _count, since}] when now - since < @window_ms ->
        :ets.update_counter(@table, peer, {2, 1})

      _ ->
        :ets.insert(@table, {peer, 1, now})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Takes up to `n` from the token bucket `key` (refilled at `rate` a second,
  holding at most `burst`), and returns how many it got. Serialised through
  this process, so concurrent requests can't overdraw a bucket. Buckets are
  bounded like the failure table (#{10_000}; cleared when full).
  """
  @spec take(term(), non_neg_integer(), number(), pos_integer()) :: non_neg_integer()
  def take(key, n, rate, burst), do: GenServer.call(__MODULE__, {:take, key, n, rate, burst})

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@buckets)
    {:reply, true, state}
  end

  def handle_call({:take, key, n, rate, burst}, _from, state) do
    now = now()
    if :ets.info(@buckets, :size) >= @max_entries, do: :ets.delete_all_objects(@buckets)

    level =
      case :ets.lookup(@buckets, key) do
        [{^key, level, at}] -> min(burst, level + (now - at) * rate / 1000)
        [] -> burst
      end

    got = min(n, trunc(level))
    :ets.insert(@buckets, {key, level - got, now})
    {:reply, got, state}
  end

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(@buckets, [:named_table, :protected, :set])
    {:ok, nil}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
