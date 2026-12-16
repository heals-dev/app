defmodule Healer.Ingest.OTLP do
  @moduledoc """
  Turns OpenTelemetry OTLP/HTTP JSON exports into signals. Only symptoms count:

    * **logs** (`/v1/logs`): records with severity ERROR or above
      (`severityNumber` 17+) become `:log` signals.
    * **traces** (`/v1/traces`): spans with status ERROR become `:telemetry`
      signals.
    * **metrics** (`/v1/metrics`): every data point of a gauge, sum or
      histogram becomes a vital reading (`:vital`, source = the metric
      name), which health contracts read (`Healer.Healing.Contracts`):
      `value` (a gauge or sum's value, a histogram's mean), a histogram's
      `count`, `bounds` and `buckets` (at most #{64} bounds), `unit`,
      `cumulative: true` for cumulative temporality, and `series`, a short
      hash of the point's attributes, so the increase of a cumulative
      counter is worked out per series. The attributes themselves are not
      copied. Numbers must be within ±10^15; a point with anything else, or
      an exponential histogram or summary, is skipped.

  The patient is the resource attribute `heals.patient`, or else
  `service.name`; a resource that repeats either is skipped. The source is the service name. The subject is the
  exception type when one is recorded, else the span name, so one kind of
  failure becomes one incident; for a generic type (Go's
  `*errors.errorString`, Python's `Exception`...) the type and the message's
  shape (`Healer.Ingest.Subject`). Bodies and messages are cut to 200 bytes;
  attributes are not copied, since they often carry request data.

  Skipped records are counted, not stored.
  """

  alias HealCore.Signal
  alias Healer.Ingest.Subject
  alias Healer.{LogText, Triage}

  @limit 200
  @error_severity 17
  @span_status_error 2

  @doc "Signals for the error log records, and how many records were skipped."
  @spec logs(map()) :: {[Signal.t()], non_neg_integer()}
  def logs(%{"resourceLogs" => resources}) when is_list(resources) do
    collect(resources, "scopeLogs", "logRecords", &log_signal/2)
  end

  def logs(_), do: {[], 0}

  @doc "Signals for the error spans, and how many spans were skipped."
  @spec traces(map()) :: {[Signal.t()], non_neg_integer()}
  def traces(%{"resourceSpans" => resources}) when is_list(resources) do
    collect(resources, "scopeSpans", "spans", &span_signal/2)
  end

  def traces(_), do: {[], 0}

  @doc "Vital readings for the data points of gauges, sums and histograms, and how many were skipped."
  @spec metrics(map()) :: {[Signal.t()], non_neg_integer()}
  def metrics(%{"resourceMetrics" => resources}) when is_list(resources) do
    {signals, skipped} = Enum.reduce(resources, {[], 0}, &collect_metrics/2)
    {Enum.reverse(signals), skipped}
  end

  def metrics(_), do: {[], 0}

  defp collect_metrics(resource, acc) do
    id = resource |> resource_attributes() |> identity()

    for scope <- List.wrap(map_get(resource, "scopeMetrics")),
        metric <- List.wrap(map_get(scope, "metrics")),
        reduce: acc do
      acc -> metric_points(metric, id, acc)
    end
  end

  @temporality_cumulative 2
  @max_bounds 64
  @max_abs 1.0e15
  @max_digits 20

  defp metric_points(%{"name" => name} = metric, {:ok, patient, _service}, acc)
       when is_binary(name) and name != "" do
    case metric_points(metric) do
      {:ok, points, data} ->
        Enum.reduce(points, acc, fn point, acc ->
          add(point_signal(point, patient, name, Map.put(data, "unit", unit(metric))), acc)
        end)

      :skip ->
        {acc_signals, skipped} = acc
        {acc_signals, skipped + max(count_points(metric), 1)}
    end
  end

  defp metric_points(metric, _id, {signals, skipped}),
    do: {signals, skipped + max(count_points(metric), 1)}

  defp metric_points(%{"gauge" => %{"dataPoints" => points}}) when is_list(points),
    do: {:ok, points, %{type: :number}}

  defp metric_points(%{"sum" => %{"dataPoints" => points} = sum}) when is_list(points),
    do: {:ok, points, %{type: :number, cumulative: cumulative?(sum)}}

  defp metric_points(%{"histogram" => %{"dataPoints" => points} = h}) when is_list(points),
    do: {:ok, points, %{type: :histogram, cumulative: cumulative?(h)}}

  defp metric_points(_metric), do: :skip

  defp count_points(metric) do
    Enum.find_value(["exponentialHistogram", "summary", "gauge", "sum", "histogram"], 0, fn k ->
      case metric[k] do
        %{"dataPoints" => points} when is_list(points) -> length(points)
        _ -> nil
      end
    end)
  end

  defp cumulative?(m), do: m["aggregationTemporality"] == @temporality_cumulative

  defp unit(%{"unit" => u}) when is_binary(u) and u != "", do: LogText.cap(u, 32)
  defp unit(_), do: nil

  defp point_signal(point, patient, name, data) when is_map(point) do
    with {:ok, fields} <- point_fields(data.type, point) do
      Signal.new(%{
        patient: patient,
        kind: :vital,
        source: Triage.field(name),
        severity: :info,
        at: nanos(point["timeUnixNano"]),
        data:
          fields
          |> Map.merge(%{"unit" => data["unit"], "series" => series(point["attributes"])})
          |> then(&if(data[:cumulative], do: Map.put(&1, "cumulative", true), else: &1))
          |> Map.reject(fn {_k, v} -> is_nil(v) end)
      })
    end
  end

  defp point_signal(_point, _patient, _name, _data), do: :skip

  defp point_fields(:number, point) do
    case number(point["asDouble"]) || number(point["asInt"]) do
      nil -> :skip
      v -> {:ok, %{"value" => v}}
    end
  end

  defp point_fields(:histogram, point) do
    count = number(point["count"])
    bounds = numbers(point["explicitBounds"] || [])
    buckets = numbers(point["bucketCounts"] || [])

    if count != nil and histogram?(bounds, buckets) do
      sum = number(point["sum"])

      {:ok,
       %{
         "count" => count,
         "value" => if(sum && count > 0, do: sum / count),
         "bounds" => bounds,
         "buckets" => if(buckets != [], do: buckets)
       }}
    else
      :skip
    end
  end

  # At most @max_bounds bounds, and one more bucket than bounds (or none).
  defp histogram?(bounds, buckets) when is_list(bounds) and is_list(buckets),
    do: length(bounds) <= @max_bounds and (buckets == [] or length(buckets) == length(bounds) + 1)

  defp histogram?(_bounds, _buckets), do: false

  defp numbers(list) when is_list(list) and length(list) <= @max_bounds + 1 do
    nums = Enum.map(list, &number/1)
    if nil in nums, do: nil, else: nums
  end

  defp numbers(_list), do: nil

  # OTLP JSON writes 64-bit integers as strings: at most 20 digits are
  # parsed (see nanos/1). Doubles may be "NaN" or "Infinity": not numbers.
  defp number(n) when is_integer(n) and abs(n) <= @max_abs, do: n
  defp number(n) when is_float(n) and abs(n) <= @max_abs, do: n

  defp number(n) when is_binary(n) and byte_size(n) <= @max_digits do
    case Integer.parse(n) do
      {i, ""} -> number(i)
      _ -> nil
    end
  end

  defp number(_n), do: nil

  # Which series a point belongs to: a hash of its attributes, never the
  # attributes (they can carry request data).
  defp series(list) do
    case list |> attrs() |> Enum.sort() do
      [] ->
        nil

      kv ->
        :sha256
        |> :crypto.hash(:erlang.term_to_binary(kv))
        |> Base.encode16(case: :lower)
        |> binary_part(0, 16)
    end
  end

  # A resource's attributes are converted once, then shared by all its records:
  # converting them per record would cost attributes × records.
  defp collect(resources, scopes_key, items_key, fun) do
    {signals, skipped} =
      Enum.reduce(resources, {[], 0}, &collect_resource(&1, &2, scopes_key, items_key, fun))

    {Enum.reverse(signals), skipped}
  end

  # The identity is worked out once per resource too: its strings are shared
  # by every record, so a long service.name must be cut once, not per record.
  defp collect_resource(resource, acc, scopes_key, items_key, fun) do
    id = resource |> resource_attributes() |> identity()

    for scope <- List.wrap(map_get(resource, scopes_key)),
        item <- List.wrap(map_get(scope, items_key)),
        reduce: acc do
      acc -> add(with({:ok, patient, service} <- id, do: fun.(item, {patient, service})), acc)
    end
  end

  defp add({:ok, s}, {acc, skipped}), do: {[s | acc], skipped}
  defp add(_, {acc, skipped}), do: {acc, skipped + 1}

  defp resource_attributes(%{"resource" => %{"attributes" => list}}), do: list
  defp resource_attributes(_), do: nil

  defp map_get(%{} = m, key), do: Map.get(m, key)
  defp map_get(_, _), do: nil

  defp log_signal(record, {patient, service}) do
    with true <- (record["severityNumber"] || 0) >= @error_severity || :skip do
      record_attrs = attrs(record["attributes"])

      Signal.new(%{
        patient: patient,
        kind: :log,
        source: service,
        subject:
          Subject.of(
            record_attrs["exception.type"],
            record_attrs["exception.message"],
            record_attrs["event.name"]
          ),
        severity: if((record["severityNumber"] || 0) >= 21, do: :critical, else: :error),
        at: nanos(record["timeUnixNano"] || record["observedTimeUnixNano"]),
        data: %{
          "severity_text" => record["severityText"],
          "body" => record |> get_in(["body", "stringValue"]) |> short(),
          "exception_message" => short(record_attrs["exception.message"]),
          "trace_id" => record["traceId"]
        }
      })
    end
  end

  defp span_signal(span, {patient, service}) do
    with true <- get_in(span, ["status", "code"]) == @span_status_error || :skip do
      exception = span |> Map.get("events", []) |> Enum.find(&(&1["name"] == "exception"))
      ex_attrs = attrs(exception && exception["attributes"])

      Signal.new(%{
        patient: patient,
        kind: :telemetry,
        source: service,
        subject:
          Subject.of(ex_attrs["exception.type"], ex_attrs["exception.message"], span["name"]),
        severity: :error,
        at: nanos(span["endTimeUnixNano"] || span["startTimeUnixNano"]),
        data: %{
          "span" => span["name"],
          "status_message" => short(get_in(span, ["status", "message"])),
          "exception_message" => short(ex_attrs["exception.message"]),
          "trace_id" => span["traceId"]
        }
      })
    end
  end

  # The patient is a key and is checked (not cut) by Triage; the source is cut
  # here, by the same rules Triage applies to every source. A resource that
  # names either more than once is skipped: which copy a collector set from
  # what it trusts can't be told (`Healer.Ingest.Limits.patient/2` reads it
  # the same way on the wire).
  @identity ["heals.patient", "service.name"]

  defp identity(list) do
    named =
      for %{"key" => key} <- List.wrap(list), key in @identity, reduce: %{} do
        acc -> Map.update(acc, key, 1, &(&1 + 1))
      end

    if Enum.any?(named, fn {_key, n} -> n > 1 end),
      do: :skip,
      else: list |> attrs() |> named_identity()
  end

  defp named_identity(resource) do
    service = resource["service.name"]
    patient = resource["heals.patient"] || service

    if is_binary(patient) and patient != "" do
      {:ok, :binary.copy(patient), Triage.field(service || patient)}
    else
      :skip
    end
  end

  # OTLP JSON attributes: [%{"key" => k, "value" => %{"stringValue" => v}}, ...]
  defp attrs(list) when is_list(list) do
    Enum.reduce(list, %{}, fn
      %{"key" => k, "value" => v}, acc ->
        case scalar(v) do
          nil -> acc
          val -> Map.put(acc, k, val)
        end

      _other, acc ->
        acc
    end)
  end

  defp attrs(_), do: %{}

  defp scalar(%{"stringValue" => v}), do: v
  defp scalar(%{"intValue" => v}), do: to_string(v)
  defp scalar(%{"boolValue" => v}), do: to_string(v)
  defp scalar(%{"doubleValue" => v}), do: to_string(v)
  defp scalar(_), do: nil

  # OTLP JSON encodes 64-bit nanosecond times as strings. A u64 has at most 20
  # digits, so anything longer is refused before it is parsed: Limits caps
  # number literals, but not strings, and turning a huge digit string into a
  # bignum costs superlinear time. Times beyond u64 fall back to now too, so a
  # 64-digit number literal cannot make DateTime.from_unix! raise.
  @max_nanos_digits 20
  @max_u64 18_446_744_073_709_551_615

  defp nanos(n) when is_binary(n) and byte_size(n) <= @max_nanos_digits do
    case Integer.parse(n) do
      {i, ""} -> nanos(i)
      _ -> DateTime.utc_now()
    end
  end

  defp nanos(n) when is_integer(n) and n > 0 and n <= @max_u64,
    do: DateTime.from_unix!(div(n, 1000), :microsecond)

  defp nanos(_), do: DateTime.utc_now()

  defp short(nil), do: nil
  defp short(s) when is_binary(s), do: LogText.cap(s, @limit)
end
