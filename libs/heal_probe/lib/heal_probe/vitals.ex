defmodule HealProbe.Vitals do
  @moduledoc """
  Vital signs for the healer's health contracts (`docs/21-health-contracts.md`):
  every `vitals_ms` (default 5 s) one reading per vital goes out as a
  `vital` signal whose source is the vital's name. Three kinds:

      vitals: [
        # Telemetry events, summarised: count, errors, mean and a histogram.
        %{name: "payments.charge", event: [:my_app, :payment, :charge],
          measurement: :duration, unit: :native,
          error: fn _m, md -> match?(%{result: :timeout}, md) end},
        # A number the app computes, read each interval.
        %{name: "queue_depth", poll: &MyApp.Queue.depth/0},
        # A process's mailbox length (a registered name or a pid).
        %{name: "mailbox.event_sink", mailbox: MyApp.EventSink}
      ]

  An event vital's reading carries `count` (events in the interval),
  `errors` (those its `error` function, given measurements and metadata,
  says failed), `value` (the mean of the measurement), and `bounds` and
  `buckets`: a histogram of the measurement, in milliseconds when `unit` is
  `:native`, `:microsecond`, `:millisecond` or `:second`, else as measured.
  `bounds:` sets the histogram's upper bounds (default
  #{inspect([1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10_000])}, at most 64).
  An interval without events sends nothing. The healer reads `p95`,
  `error_rate` and the rest from these (`Healer.Healing.Contracts`).

  Counting is lock-free (ETS counters updated in the process that emits the
  event), and a handler that fails counts nothing rather than detaching. A
  measurement beyond 1.0e15 (in milliseconds for times) is dropped. A
  `poll` function runs in a task with a 1 s limit; a result that isn't a
  number is skipped. Only numbers leave the app.
  """
  use GenServer

  alias HealCore.Signal

  @default_bounds [1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10_000]
  @max_bounds 64
  @max_vitals 64
  @poll_timeout_ms 1_000
  # Sums are kept in thousandths, as ETS counters are integers.
  @scale 1_000
  # A measurement beyond this (in the vital's unit, ms for times) is dropped:
  # the sum must still turn into a float when it is read.
  @max_measurement 1.0e15

  @type vital :: map()

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Checks vital specs: `:ok` or `{:error, why}`."
  @spec validate([vital()]) :: :ok | {:error, String.t()}
  def validate(vitals) when is_list(vitals) and length(vitals) <= @max_vitals do
    with nil <- Enum.find_value(vitals, &invalid/1),
         names = Enum.map(vitals, & &1.name),
         true <-
           length(Enum.uniq(names)) == length(names) || {:error, "vital names must be unique"} do
      :ok
    end
  end

  def validate(_vitals), do: {:error, "vitals must be a list of at most #{@max_vitals}"}

  defp invalid(%{name: name} = v) when is_binary(name) and byte_size(name) in 1..255 do
    cond do
      # A signal's source never holds the fingerprint's separator
      # (HealCore.Signal refuses it), so no reading of this vital could be sent.
      String.contains?(name, <<0x1F>>) ->
        {:error, "vital #{inspect(name)}: a name can't hold 0x1F"}

      event?(v[:event]) ->
        bounds_error(v[:bounds])

      is_function(v[:poll], 0) ->
        nil

      Map.has_key?(v, :mailbox) and (is_atom(v.mailbox) or is_pid(v.mailbox)) ->
        nil

      true ->
        {:error, "vital #{inspect(name)} needs event:, poll: (a 0-arity function) or mailbox:"}
    end
  end

  defp invalid(v), do: {:error, "a vital needs a name (1 to 255 bytes): #{inspect(v)}"}

  defp event?(e), do: is_list(e) and e != [] and Enum.all?(e, &is_atom/1)

  defp bounds_error(nil), do: nil

  defp bounds_error(b) when is_list(b) and b != [] and length(b) <= @max_bounds do
    if Enum.all?(b, &is_number/1) and b == Enum.sort(b),
      do: nil,
      else: {:error, "bounds must be ascending numbers"}
  end

  defp bounds_error(_b), do: {:error, "bounds must be a list of 1 to #{@max_bounds} numbers"}

  @doc "Sends a reading of every vital now (tests)."
  @spec report() :: :ok
  def report, do: GenServer.call(__MODULE__, :report)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    patient = Keyword.fetch!(opts, :patient)
    vitals = Keyword.get(opts, :vitals, [])

    case validate(vitals) do
      :ok ->
        table = :ets.new(__MODULE__, [:public, :set, write_concurrency: true])
        vitals = Enum.map(vitals, &Map.put_new(&1, :bounds, @default_bounds))
        handlers = attach(vitals, table)
        interval = Keyword.get(opts, :vitals_ms, 5_000)
        schedule(interval)

        {:ok,
         %{patient: patient, vitals: vitals, table: table, handlers: handlers, interval: interval}}

      {:error, why} ->
        {:stop, {:invalid_vitals, why}}
    end
  end

  @impl true
  def handle_info(:report, s) do
    send_readings(s)
    schedule(s.interval)
    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def handle_call(:report, _from, s) do
    send_readings(s)
    {:reply, :ok, s}
  end

  @impl true
  def terminate(_reason, s), do: Enum.each(s.handlers, &:telemetry.detach/1)

  defp schedule(ms) when is_integer(ms) and ms > 0, do: Process.send_after(self(), :report, ms)
  defp schedule(_ms), do: :ok

  defp attach(vitals, table) do
    for v <- vitals, is_list(v[:event]) do
      id = {__MODULE__, v.name}
      _ = :telemetry.detach(id)
      :ok = :telemetry.attach(id, v.event, &__MODULE__.handle/4, %{vital: v, table: table})
      id
    end
  end

  @doc false
  def handle(_event, measurements, metadata, %{vital: v, table: table}) do
    with value when is_number(value) <- Map.get(measurements, v[:measurement] || :duration),
         ms = to_unit(value, v[:unit]),
         true <- abs(ms) <= @max_measurement do
      name = v.name
      bucket = Enum.find_index(v.bounds, &(ms <= &1)) || length(v.bounds)
      # The app's error function runs first: if it raises, exits or throws,
      # the event counts nothing (not a success).
      error? = error?(v[:error], measurements, metadata)
      bump(table, {name, :count}, 1)
      bump(table, {name, :sum}, round(ms * @scale))
      bump(table, {name, bucket}, 1)
      if error?, do: bump(table, {name, :errors}, 1)
    end

    :ok
  rescue
    _ -> :ok
  catch
    # :telemetry detaches a handler that exits or throws, for good.
    _, _ -> :ok
  end

  defp error?(fun, m, md) when is_function(fun, 2), do: fun.(m, md) == true
  defp error?(_fun, _m, _md), do: false

  defp bump(table, key, by), do: :ets.update_counter(table, key, by, {key, 0})

  defp to_unit(v, :native), do: System.convert_time_unit(round(v), :native, :microsecond) / 1000
  defp to_unit(v, :microsecond), do: v / 1000
  defp to_unit(v, :second), do: v * 1000
  defp to_unit(v, _unit), do: v

  defp send_readings(s) do
    for v <- s.vitals, data = reading(v, s.table), data != nil do
      {:ok, signal} =
        Signal.new(%{
          patient: s.patient,
          kind: :vital,
          source: v.name,
          severity: :info,
          data: data
        })

      HealProbe.Collector.push(signal)
    end

    :ok
  end

  # Takes what was counted since the last reading: each counter goes down by
  # what was read, so events counted meanwhile are kept for the next one.
  defp reading(%{event: _} = v, table) do
    case take(table, {v.name, :count}) do
      0 ->
        nil

      count ->
        sum = take(table, {v.name, :sum}) / @scale
        buckets = for i <- 0..length(v.bounds), do: take(table, {v.name, i})

        %{
          "count" => count,
          "errors" => take(table, {v.name, :errors}),
          "value" => Float.round(sum / count, 3),
          "bounds" => v.bounds,
          "buckets" => buckets,
          "unit" => if(v[:unit] in [:native, :microsecond, :millisecond, :second], do: "ms")
        }
        |> Map.reject(fn {_k, val} -> is_nil(val) end)
    end
  end

  defp reading(%{poll: fun}, _table) do
    task = Task.async(fn -> fun.() end)

    case Task.yield(task, @poll_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, n} when is_number(n) -> %{"value" => n}
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp reading(%{mailbox: who}, _table) do
    pid = if is_pid(who), do: who, else: Process.whereis(who)

    case pid && Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> %{"value" => n}
      _ -> nil
    end
  end

  defp take(table, key) do
    case :ets.lookup(table, key) do
      [{^key, n}] when n != 0 ->
        :ets.update_counter(table, key, -n)
        n

      _ ->
        0
    end
  end
end
