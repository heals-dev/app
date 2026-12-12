defmodule Healer.Healing.Contract.Eval do
  @moduledoc """
  The native contract engine: pure functions from a rule and the readings
  in its window to a verdict with its evidence. Deterministic: the same
  rule and readings always give the same answer. `Healer.Healing.Health`
  fetches the readings (bounded) and combines the rules.

  ## Readings

  A vital reading is the `data` of a `vital` signal. Only these fields are
  read, and only when they are numbers within ±10^15 (anything else in a
  reading is ignored, never converted: a string is not a number here):

    * `value`: the reading;
    * `count`, `errors`: events in the reading's interval and how many
      failed (for `error_rate`);
    * `bounds`, `buckets`: a histogram (at most #{64} ascending bounds,
      one more bucket than bounds, counts never negative), for percentiles;
    * `cumulative: true`: counts are totals since some start (an OTLP
      cumulative sum or histogram), so what happened in the window is the
      increase between readings of the same `series` (a short string),
      with a drop taken as a reset.

  Without `cumulative`, readings are per interval and are summed.

  ## Percentiles

  With histograms in the window, their buckets are merged (those with the
  first one's bounds; others are counted as `mismatched` and left out) and
  the percentile is interpolated linearly in its bucket, as Prometheus'
  `histogram_quantile` does; the open last bucket gives its lower bound.
  Without, it is the nearest-rank percentile of the values.
  """

  alias Healer.Healing.Contract.Rule

  @max_abs 1.0e15
  @max_bounds 64

  @type verdict :: :healthy | :degraded | :unknown
  @type evidence :: %{
          required(:rule) => String.t(),
          required(:verdict) => verdict(),
          optional(atom()) => term()
        }

  @doc """
  A rule's verdict over its input: a count (`:count` and `:absent` rules),
  readings (`[data]`, oldest first, for `:vital` and single-vital
  `:error_rate`) or `{errors, total}` readings for a two-vital
  `:error_rate`. `missing:` overrides what an empty window means.
  """
  @spec rule(Rule.t(), term(), keyword()) :: evidence()
  def rule(rule, input, opts \\ [])

  def rule(%Rule{type: :count} = r, n, _opts) when is_integer(n),
    do: compare(r, n, %{samples: n})

  def rule(%Rule{type: :absent} = r, n, _opts) when is_integer(n),
    do: base(r, if(n == 0, do: :degraded, else: :healthy), %{samples: n})

  def rule(%Rule{type: :vital} = r, data, opts) when is_list(data) do
    readings = Enum.flat_map(data, &reading/1)

    case aggregate(r.agg, readings) do
      {:ok, value, extra} ->
        compare(r, value, Map.merge(%{samples: length(readings)}, extra))

      # No readings at all is a count of 0 only for a rule that 0 breaches
      # (`below:`): that is the failure it looks for. Otherwise nothing was
      # seen, and the rule's (or the caller's) `missing` decides.
      {:missing, extra} when r.agg == :count and readings == [] ->
        if holds?(r.op, 0, r.threshold),
          do: compare(r, 0, %{samples: 0}),
          else: missing(r, opts, Map.put(extra, :samples, 0))

      {:missing, extra} ->
        missing(r, opts, Map.put(extra, :samples, length(readings)))
    end
  end

  def rule(%Rule{type: :error_rate, vital: {_e, _t}} = r, {errors, total}, opts) do
    e = Enum.flat_map(errors, &reading/1)
    t = Enum.flat_map(total, &reading/1)
    samples = length(e) + length(t)
    ratio(r, total(e, :value), total(t, :value), samples, opts)
  end

  def rule(%Rule{type: :error_rate} = r, data, opts) when is_list(data) do
    readings = data |> Enum.flat_map(&reading/1) |> Enum.filter(&(&1[:count] && &1[:errors]))
    ratio(r, total(readings, :errors), total(readings, :count), length(readings), opts)
  end

  defp ratio(r, errors, total, samples, opts) do
    if total > 0,
      do: compare(r, errors / total, %{samples: samples, errors: num(errors), total: num(total)}),
      else: missing(r, opts, %{samples: samples})
  end

  @doc """
  The patient's verdict from its rules' evidence: `:degraded` if any rule
  is, else `:unknown` if any rule is, else `:healthy`. A known failure
  outweighs a rule that can't tell.
  """
  @spec combine([evidence()]) :: verdict()
  def combine(evidence) do
    verdicts = Enum.map(evidence, & &1.verdict)

    cond do
      :degraded in verdicts -> :degraded
      :unknown in verdicts -> :unknown
      true -> :healthy
    end
  end

  @doc "Whether `value op threshold` holds."
  @spec holds?(Rule.op(), number(), number()) :: boolean()
  def holds?(:>, v, t), do: v > t
  def holds?(:>=, v, t), do: v >= t
  def holds?(:<, v, t), do: v < t
  def holds?(:<=, v, t), do: v <= t

  defp compare(r, value, extra) do
    verdict = if holds?(r.op, value, r.threshold), do: :degraded, else: :healthy
    base(r, verdict, Map.merge(extra, %{value: num(value), op: r.op, threshold: r.threshold}))
  end

  defp missing(r, opts, extra),
    do: base(r, Keyword.get(opts, :missing, r.missing), Map.put(extra, :missing, true))

  defp base(r, verdict, extra), do: Map.merge(%{rule: r.name, verdict: verdict}, extra)

  # Evidence numbers: whole floats (JSON numbers from a probe are doubles)
  # as integers, the rest to three decimals.
  defp num(v) when is_float(v) and v == trunc(v), do: trunc(v)
  defp num(v) when is_float(v), do: Float.round(v, 3)
  defp num(v), do: v

  @doc """
  The fields of one reading that the engine reads, checked: `[reading]`, or
  `[]` when it has none of them in a usable form.
  """
  @spec reading(term()) :: [map()]
  def reading(%{} = data) do
    r =
      %{
        value: number(data["value"]),
        count: count(data["count"]),
        errors: count(data["errors"]),
        hist: histogram(data["bounds"], data["buckets"]),
        cumulative: data["cumulative"] == true,
        series: series(data["series"])
      }

    if r.value == nil and r.count == nil and r.hist == nil, do: [], else: [r]
  end

  def reading(_data), do: []

  defp number(n) when is_integer(n) and abs(n) <= @max_abs, do: n
  defp number(n) when is_float(n) and abs(n) <= @max_abs, do: n
  defp number(_n), do: nil

  defp count(n) do
    case number(n) do
      c when is_number(c) and c >= 0 -> c
      _ -> nil
    end
  end

  defp series(s) when is_binary(s) and byte_size(s) <= 64, do: s
  defp series(_s), do: nil

  defp histogram(bounds, buckets)
       when is_list(bounds) and is_list(buckets) and length(bounds) <= @max_bounds and
              length(buckets) == length(bounds) + 1 do
    b = Enum.map(bounds, &number/1)
    c = Enum.map(buckets, &count/1)

    if nil in b or nil in c or b != Enum.sort(b),
      do: nil,
      else: {b, c}
  end

  defp histogram(_bounds, _buckets), do: nil

  # What a field adds up to over the window: summed for per-interval
  # readings; for cumulative ones, the increase per series (a drop is a
  # reset: the new total counts from zero).
  defp total(readings, field) do
    {cumulative, deltas} = Enum.split_with(readings, & &1.cumulative)
    sum = deltas |> Enum.map(&(&1[field] || 0)) |> Enum.sum()

    increase =
      cumulative
      |> Enum.group_by(& &1.series)
      |> Enum.map(fn {_series, rs} -> increase(Enum.map(rs, &(&1[field] || 0))) end)
      |> Enum.sum()

    sum + increase
  end

  defp increase([first | rest]) do
    {_last, acc} =
      Enum.reduce(rest, {first, 0}, fn v, {prev, acc} ->
        if v >= prev, do: {v, acc + v - prev}, else: {v, acc + v}
      end)

    acc
  end

  defp increase([]), do: 0

  @quantiles %{p50: 0.5, p90: 0.9, p95: 0.95, p99: 0.99}

  defp aggregate(agg, readings) when is_map_key(@quantiles, agg) do
    q = @quantiles[agg]

    case Enum.filter(readings, & &1.hist) do
      [] -> values(readings, &{:ok, nearest_rank(&1, q), %{}})
      hists -> hist_quantile(hists, q)
    end
  end

  defp aggregate(:count, []), do: {:missing, %{}}
  defp aggregate(:count, readings), do: {:ok, length(readings), %{}}

  defp aggregate(:increase, readings) do
    rs = Enum.filter(readings, & &1.value)

    if increase_seen?(rs),
      do: {:ok, total(rs, :value), %{}},
      else: {:missing, %{}}
  end

  defp aggregate(agg, readings) do
    values(readings, fn vs ->
      {:ok,
       case agg do
         :last -> List.last(vs)
         :min -> Enum.min(vs)
         :max -> Enum.max(vs)
         :avg -> Enum.sum(vs) / length(vs)
         :sum -> Enum.sum(vs)
         :delta -> List.last(vs) - hd(vs)
       end, %{}}
    end)
  end

  # An increase needs a per-interval reading, or two readings of one
  # cumulative series: a single cumulative reading says nothing about it.
  defp increase_seen?(readings) do
    {cumulative, deltas} = Enum.split_with(readings, & &1.cumulative)

    deltas != [] or
      cumulative |> Enum.frequencies_by(& &1.series) |> Enum.any?(fn {_s, n} -> n >= 2 end)
  end

  defp values(readings, fun) do
    case readings |> Enum.map(& &1.value) |> Enum.reject(&is_nil/1) do
      [] -> {:missing, %{}}
      vs -> fun.(vs)
    end
  end

  defp nearest_rank(values, q) do
    sorted = Enum.sort(values)
    Enum.at(sorted, max(ceil(q * length(sorted)) - 1, 0))
  end

  defp hist_quantile([first | _] = hists, q) do
    {bounds, _} = first.hist
    {same, other} = Enum.split_with(hists, fn h -> elem(h.hist, 0) == bounds end)
    counts = merge(same)
    total = Enum.sum(counts)
    extra = if other == [], do: %{}, else: %{mismatched: length(other)}

    if total > 0,
      do: {:ok, quantile(bounds, counts, q * total), Map.put(extra, :events, num(total))},
      else: {:missing, extra}
  end

  # Bucket counts in the window: summed per-interval histograms, plus the
  # increase of each cumulative series (last minus first; on a reset, last).
  defp merge(hists) do
    {cumulative, deltas} = Enum.split_with(hists, & &1.cumulative)

    increases =
      cumulative
      |> Enum.group_by(& &1.series)
      |> Enum.flat_map(fn
        {_s, [_only]} ->
          []

        {_s, rs} ->
          {_b, first} = hd(rs).hist
          {_b, last} = List.last(rs).hist
          diff = Enum.zip_with(last, first, &(&1 - &2))
          [if(Enum.any?(diff, &(&1 < 0)), do: last, else: diff)]
      end)

    (Enum.map(deltas, &elem(&1.hist, 1)) ++ increases)
    |> Enum.zip_with(&Enum.sum/1)
  end

  defp quantile(bounds, counts, rank) do
    counts
    |> Enum.with_index()
    |> Enum.reduce_while(0, fn {c, i}, below ->
      if below + c >= rank and c > 0,
        do: {:halt, {:at, i, below, c}},
        else: {:cont, below + c}
    end)
    |> case do
      {:at, i, below, c} when i < length(bounds) ->
        upper = Enum.at(bounds, i)
        lower = if i == 0, do: min(0, upper), else: Enum.at(bounds, i - 1)
        lower + (upper - lower) * (rank - below) / c

      _open_bucket ->
        List.last(bounds) || 0
    end
  end
end
