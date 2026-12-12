defmodule Healer.Ingest.Throttle do
  @moduledoc """
  Failed bearer-token attempts on HTTP ingest, per remote address: past
  #{10} failures in a minute, further wrong tokens from the address get `429`
  until the minute is up (a valid token still gets through: see
  `Healer.Ingest.Router.authorize/2`). The table is bounded
  (#{10_000} addresses): when full, it is cleared, which only ever lets an
  attacker start counting again, never in.

  It also holds the senders' token buckets (`take/5`): HTTP ingest's, and the
  probe link's signal rate, which every session of a sender shares. Buckets
  come in three classes, each in its own bounded table (#{10_000} keys):
  `:principal` for keys only an authenticated sender makes (its principal,
  its credential), `:open` for keys anyone can make before authenticating
  (a remote address), and `:approvals` for the approvals API's keys of
  proven approvers and webhooks, so neither an unauthenticated client nor
  a sender inventing names (patients, say) ever pushes out an approver's
  bucket. When a table is full, a new
  key first evicts the buckets that have refilled (forgetting them loses
  nothing), then the least recently used ones, a tenth of the table at a
  time; it is never cleared, so filling it never resets every bucket.

  A key may hold names an outside party chose (a patient, a credential): a
  binary in it is copied, so the table never keeps the request body it was
  sliced from alive, and one longer than #{255} bytes is kept as its SHA-256,
  so the tables are bounded in bytes as well as in keys, whatever the caller.

  `slot/4` bounds how many processes run a piece of work at once (the
  approvals API's signature checks past every bucket, say): a slot whose
  holder died is taken back, so a killed holder never shrinks the bound.
  """
  use GenServer

  require Logger

  @table __MODULE__
  @buckets Module.concat(__MODULE__, Buckets)
  @open_buckets Module.concat(__MODULE__, OpenBuckets)
  @approvals_buckets Module.concat(__MODULE__, ApprovalsBuckets)
  @dropped Module.concat(__MODULE__, Dropped)
  @slots Module.concat(__MODULE__, Slots)
  @slot_poll_ms 2
  @max_failures 10
  @window_ms 60_000
  @max_entries 10_000
  @key_bytes 255
  @classes [:principal, :open, :approvals]

  @type class :: :principal | :open | :approvals

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Whether this address has used up its failed attempts for now."
  @spec blocked?(term()) :: boolean()
  def blocked?(peer) do
    now = now()
    peer = key(peer)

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
    peer = key(peer)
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
  this process, so concurrent requests can't overdraw a bucket. `class` is
  `:principal` (the default: a key only an authenticated sender makes),
  `:open` (a key anyone can make, such as a remote address) or `:approvals`
  (the approvals API's proven approvers and webhooks); each class has its
  own bounded table (see the module doc).
  """
  @spec take(term(), non_neg_integer(), number(), pos_integer(), class()) :: non_neg_integer()
  def take(key, n, rate, burst, class \\ :principal) when class in @classes,
    do: GenServer.call(__MODULE__, {:take, table(class), key(key), n, rate, burst})

  @doc """
  Whether `take/5` would get at least one from the bucket `key` of `class`
  now, read without a call and without taking anything.
  """
  @spec room?(term(), number(), pos_integer(), class()) :: boolean()
  def room?(key, rate, burst, class \\ :principal) when class in @classes do
    key = key(key)

    case :ets.lookup(table(class), key) do
      [{^key, level, at, _rate, _burst}] -> min(burst, level + (now() - at) * rate / 1000) >= 1
      [] -> true
    end
  rescue
    ArgumentError -> true
  end

  @doc """
  Whether the bucket `key` of `class` is held now (`take/5` made it and it
  was not evicted since), read without a call.
  """
  @spec known?(term(), class()) :: boolean()
  def known?(key, class) when class in @classes,
    do: :ets.member(table(class), key(key))

  @doc """
  A log line's token from the bucket `key` (`take/5`, of `class`):
  `{:ok, dropped}` when the line may be written, with how many lines of
  this key were dropped since the last one written, or `:drop` (counted).
  """
  @spec log_line(term(), number(), pos_integer(), class()) :: {:ok, non_neg_integer()} | :drop
  def log_line(key, rate, burst, class \\ :principal) when class in @classes,
    do: GenServer.call(__MODULE__, {:log, table(class), key(key), rate, burst})

  @doc """
  Writes the warning `text.()` within the log budget `key` (`log_line/3`),
  noting how many earlier lines were dropped; returns whether it was written.
  """
  @spec warn(term(), (-> String.t()), number(), pos_integer()) :: boolean()
  def warn(key, text, rate \\ 1, burst \\ 10) do
    case log_line(key, rate, burst) do
      {:ok, 0} ->
        Logger.warning(text.())
        true

      {:ok, n} ->
        Logger.warning(text.() <> " (#{n} earlier warnings dropped)")
        true

      :drop ->
        false
    end
  catch
    :exit, _ -> false
  end

  @doc """
  Runs `fun` holding one of the `max` slots of `name`, waiting up to
  `wait_ms` for one to be free; returns its result, or `:busy` if none was
  free in time. At most `max` processes run under `name` at once.
  """
  @spec slot(term(), non_neg_integer(), non_neg_integer(), (-> result)) :: result | :busy
        when result: term()
  def slot(name, max, wait_ms, fun),
    do: slot_until(name, max, now() + wait_ms, fun)

  defp slot_until(name, max, deadline, fun) do
    case Enum.find(1..max//1, &:ets.insert_new(@slots, {{name, &1}, self()})) do
      nil ->
        # Slots whose holders died (killed mid-work) are taken back.
        free_dead(name, max)

        if now() < deadline do
          Process.sleep(@slot_poll_ms)
          slot_until(name, max, deadline, fun)
        else
          :busy
        end

      i ->
        try do
          fun.()
        after
          :ets.delete_object(@slots, {{name, i}, self()})
        end
    end
  end

  defp free_dead(name, max) do
    for i <- 1..max//1,
        [{k, pid}] <- [:ets.lookup(@slots, {name, i})],
        not Process.alive?(pid),
        do: :ets.delete_object(@slots, {k, pid})
  end

  # The key as it is kept (see the module doc); in the caller, so a slice
  # is never even sent to this process.
  @doc false
  @spec key(term()) :: term()
  def key(b) when is_binary(b) and byte_size(b) > @key_bytes,
    do: {:sha256, :crypto.hash(:sha256, b)}

  def key(b) when is_binary(b), do: :binary.copy(b)
  def key(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.map(&key/1) |> List.to_tuple()
  def key(other), do: other

  defp table(:principal), do: @buckets
  defp table(:open), do: @open_buckets
  defp table(:approvals), do: @approvals_buckets

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@buckets)
    :ets.delete_all_objects(@open_buckets)
    :ets.delete_all_objects(@approvals_buckets)
    :ets.delete_all_objects(@dropped)
    {:reply, true, state}
  end

  def handle_call({:log, table, key, rate, burst}, from, state) do
    case handle_call({:take, table, key, 1, rate, burst}, from, state) do
      {:reply, 1, state} ->
        dropped =
          case :ets.take(@dropped, key) do
            [{^key, n}] -> n
            [] -> 0
          end

        {:reply, {:ok, dropped}, state}

      {:reply, 0, state} ->
        # Bounded like the buckets; clearing it only loses counts.
        if :ets.info(@dropped, :size) >= @max_entries, do: :ets.delete_all_objects(@dropped)
        :ets.update_counter(@dropped, key, 1, {key, 0})
        {:reply, :drop, state}
    end
  end

  def handle_call({:take, table, key, n, rate, burst}, _from, state) do
    now = now()

    level =
      case :ets.lookup(table, key) do
        [{^key, level, at, _rate, _burst}] ->
          min(burst, level + (now - at) * rate / 1000)

        [] ->
          if :ets.info(table, :size) >= @max_entries, do: evict(table, now)
          burst
      end

    got = min(n, trunc(level))
    :ets.insert(table, {key, level - got, now, rate, burst})
    {:reply, got, state}
  end

  # Room for new keys: first the buckets that have refilled (a missing key
  # is a full bucket, so forgetting them changes nothing), then, if that
  # frees less than a tenth of the table, the least recently used.
  defp evict(table, now) do
    want = div(@max_entries, 10)

    full =
      :ets.foldl(
        fn {key, level, at, rate, burst}, acc ->
          if level + (now - at) * rate / 1000 >= burst, do: [key | acc], else: acc
        end,
        [],
        table
      )

    Enum.each(full, &:ets.delete(table, &1))

    if length(full) < want do
      table
      |> :ets.select([{{:"$1", :_, :"$2", :_, :_}, [], [{{:"$2", :"$1"}}]}])
      |> Enum.sort()
      |> Enum.take(want - length(full))
      |> Enum.each(fn {_at, key} -> :ets.delete(table, key) end)
    end
  end

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(@buckets, [:named_table, :protected, :set])
    :ets.new(@open_buckets, [:named_table, :protected, :set])
    :ets.new(@approvals_buckets, [:named_table, :protected, :set])
    :ets.new(@dropped, [:named_table, :protected, :set])
    :ets.new(@slots, [:named_table, :public, :set, write_concurrency: true])
    {:ok, nil}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
