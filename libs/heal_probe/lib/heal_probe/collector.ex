defmodule HealProbe.Collector do
  @moduledoc """
  Buffers signals and hands them to a sink in batches.

  The buffer is bounded, by count (`:max_buffer`) and by the signals' encoded
  bytes (`:max_buffer_bytes`, #{4} MiB, as in the Go link). When it's full a
  signal is dropped and counted, and the count goes out with the next batch
  that is delivered (`SignalBatch.dropped`): the oldest signal of the
  fingerprint (`HealCore.Signal.fingerprint/1`) with the most signals
  buffered, or the oldest signal when no fingerprint has more than one. So a
  flood of one problem (a process crashed over and over, a telemetry rule
  that matches every request) pushes out its own signals, not other ones.

  Each fingerprint may also add at most `:fingerprint_limit` signals per
  `:fingerprint_window_ms` (10 a second); the rest in that window are
  dropped and counted as they arrive. The fingerprints counted in one window
  are bounded by `:max_buffer`; past that, the new ones share one count. A signal that could never be sent (over 64 KiB
  encoded, see `HealProbe.Clean.sendable?/1`) is dropped and counted as it
  arrives, so it never sits in the buffer while the healer is away. A batch
  the sink can't take, or a sink that raises or exits, leaves it in the buffer.

  The mailbox is bounded as well. Delivery calls the sink (the link) from the
  collector, so while the link is stalled the collector takes no new pushes;
  `push/1` then drops a signal and counts it (reported like any other drop)
  when twice `max_buffer` pushes are already waiting, instead of letting them
  pile up.

  Options: `:sink` (`(signals, dropped) -> :ok | {:error, term}`),
  `:max_buffer` (1000), `:max_buffer_bytes` (4 MiB), `:batch_size` (100),
  `:flush_ms` (500), `:fingerprint_limit` (10), `:fingerprint_window_ms`
  (1000).
  """
  use GenServer

  alias HealCore.Signal

  # Shared with pushing processes: signals shed at intake, and the mailbox
  # bound (twice max_buffer). Made once per node and kept across restarts, so
  # a count isn't lost with a crashed collector; set before the collector is
  # registered, so a push never sees a bound of 0.
  @shed 1
  @bound 2
  @max_buffer_bytes 4 * 1024 * 1024

  def start_link(opts) do
    :atomics.put(counters(), @bound, 2 * Keyword.get(opts, :max_buffer, 1000))
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Queues a signal, made safe to send first (`HealProbe.Clean`: valid UTF-8,
  bounded). A no-op when the probe isn't running.
  """
  @spec push(Signal.t()) :: :ok
  def push(%Signal{} = signal) do
    with pid when is_pid(pid) <- Process.whereis(__MODULE__) do
      if backed_up?(pid),
        do: :atomics.add(counters(), @shed, 1),
        else: GenServer.cast(pid, {:push, HealProbe.Clean.signal(signal)})
    end

    :ok
  end

  @doc """
  Counts one signal the probe could not make (`HealCore.Signal.new/1`
  refused it) as dropped: it is reported with the next batch like any other
  drop. A no-op when the probe isn't running.
  """
  @spec drop() :: :ok
  def drop do
    if Process.whereis(__MODULE__), do: :atomics.add(counters(), @shed, 1)
    :ok
  end

  defp counters do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        ref = :atomics.new(2, signed: true)
        :persistent_term.put(__MODULE__, ref)
        ref

      ref ->
        ref
    end
  end

  # Twice as many pushes waiting as the buffer holds: the collector is stuck in
  # a delivery (a stalled link), and most of them would push an older signal
  # out of the buffer anyway. A burst the collector is merely busy with passes.
  defp backed_up?(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> n >= :atomics.get(counters(), @bound)
      nil -> false
    end
  end

  defp shed, do: :atomics.get(counters(), @shed)

  @doc "Tries to deliver everything buffered now."
  @spec flush() :: :ok
  def flush, do: GenServer.call(__MODULE__, :flush)

  @doc "Counters: buffered (signals and their encoded bytes), sent, dropped (pending report) and failed deliveries."
  @spec stats() :: map()
  def stats, do: GenServer.call(__MODULE__, :stats)

  @impl true
  def init(opts) do
    state = %{
      sink: Keyword.fetch!(opts, :sink),
      max: Keyword.get(opts, :max_buffer, 1000),
      max_bytes: Keyword.get(opts, :max_buffer_bytes, @max_buffer_bytes),
      batch: Keyword.get(opts, :batch_size, 100),
      every: Keyword.get(opts, :flush_ms, 500),
      limit: Keyword.get(opts, :fingerprint_limit, 10),
      window: Keyword.get(opts, :fingerprint_window_ms, 1000),
      # Signals admitted per fingerprint in the current window (at most :max
      # fingerprints, then :other), and when that window started.
      seen: %{},
      window_at: now(),
      queue: :queue.new(),
      # Signals in the queue per fingerprint (at most :max entries).
      held: %{},
      size: 0,
      # The encoded bytes of the signals in the queue ({signal, bytes,
      # fingerprint} each).
      bytes: 0,
      dropped: 0,
      sent: 0,
      failed: 0
    }

    schedule(state.every)
    {:ok, state}
  end

  @impl true
  def handle_cast({:push, signal}, s) do
    case HealProbe.Clean.wire_size(signal) do
      {:ok, bytes} -> admit(signal, bytes, s)
      :error -> {:noreply, %{s | dropped: s.dropped + 1}}
    end
  end

  # One fingerprint adds at most :limit signals per window; the rest are
  # dropped and counted.
  defp admit(signal, bytes, s) do
    s = window(s)
    fp = Signal.fingerprint(signal)
    key = if Map.has_key?(s.seen, fp) or map_size(s.seen) < s.max, do: fp, else: :other

    case Map.get(s.seen, key, 0) do
      n when n >= s.limit -> {:noreply, %{s | dropped: s.dropped + 1}}
      n -> push(signal, bytes, fp, %{s | seen: Map.put(s.seen, key, n + 1)})
    end
  end

  defp window(s) do
    now = now()

    if now - s.window_at >= s.window,
      do: %{s | seen: %{}, window_at: now},
      else: s
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp push(signal, bytes, fp, s) do
    s = %{
      s
      | queue: :queue.in({signal, bytes, fp}, s.queue),
        held: Map.update(s.held, fp, 1, &(&1 + 1)),
        size: s.size + 1,
        bytes: s.bytes + bytes
    }

    s = trim(s)
    {:noreply, if(s.size >= s.batch, do: deliver(s), else: s)}
  end

  # Past either bound, drops the oldest signal of the fingerprint with the
  # most signals buffered, or the oldest signal when none has more than one.
  defp trim(s) do
    if s.size > s.max or (s.bytes > s.max_bytes and s.size > 0) do
      {{_signal, bytes, fp}, queue} = evict(s)

      trim(%{
        s
        | queue: queue,
          held: release(s.held, [fp]),
          size: s.size - 1,
          bytes: s.bytes - bytes,
          dropped: s.dropped + 1
      })
    else
      s
    end
  end

  defp evict(s) do
    case Enum.max_by(s.held, fn {_fp, n} -> n end) do
      {fp, n} when n > 1 ->
        {before, [hit | rest]} =
          s.queue |> :queue.to_list() |> Enum.split_while(fn {_, _, f} -> f != fp end)

        {hit, :queue.from_list(before ++ rest)}

      _ ->
        {{:value, hit}, queue} = :queue.out(s.queue)
        {hit, queue}
    end
  end

  defp release(held, fps) do
    Enum.reduce(fps, held, fn fp, held ->
      case Map.fetch!(held, fp) do
        1 -> Map.delete(held, fp)
        n -> Map.put(held, fp, n - 1)
      end
    end)
  end

  @impl true
  def handle_call(:flush, _from, s), do: {:reply, :ok, drain(s)}

  def handle_call(:stats, _from, s),
    do:
      {:reply,
       %{
         buffered: s.size,
         buffered_bytes: s.bytes,
         sent: s.sent,
         dropped: s.dropped + shed(),
         failed: s.failed
       }, s}

  @impl true
  def handle_info(:flush, s) do
    schedule(s.every)
    {:noreply, drain(s)}
  end

  # Delivers batch after batch until the buffer is empty or the sink refuses.
  defp drain(%{size: 0} = s), do: s

  defp drain(s) do
    before = s.size
    s = deliver(s)
    if s.size < before, do: drain(s), else: s
  end

  defp deliver(s) do
    n = min(s.batch, s.size)
    {front, rest} = :queue.split(n, s.queue)

    shed = shed()

    {signals, sizes, fps} =
      front
      |> :queue.to_list()
      |> Enum.reduce({[], [], []}, fn {signal, bytes, fp}, {ss, bs, fs} ->
        {[signal | ss], [bytes | bs], [fp | fs]}
      end)

    signals = Enum.reverse(signals)

    case sink(s, signals, s.dropped + shed) do
      :ok ->
        :atomics.sub(counters(), @shed, shed)

        %{
          s
          | queue: rest,
            held: release(s.held, fps),
            size: s.size - n,
            bytes: s.bytes - Enum.sum(sizes),
            sent: s.sent + n,
            dropped: 0
        }

      {:error, _} ->
        %{s | failed: s.failed + 1}
    end
  end

  # A sink that raises or exits (a link call that timed out) is a failed
  # delivery, never a crash that would lose the buffer.
  defp sink(s, signals, dropped) do
    s.sink.(signals, dropped)
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp schedule(ms), do: Process.send_after(self(), :flush, ms)
end
