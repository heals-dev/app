defmodule Healer.Ingest.OTLP do
  @moduledoc """
  Turns OpenTelemetry OTLP/HTTP JSON exports into signals. Only symptoms count:

    * **logs** (`/v1/logs`): records with severity ERROR or above
      (`severityNumber` 17+) become `:log` signals.
    * **traces** (`/v1/traces`): spans with status ERROR become `:telemetry`
      signals.

  The patient is the resource attribute `heals.patient`, or else
  `service.name`. The source is the service name. The subject is the
  exception type when one is recorded, else the span name, so one kind of
  failure becomes one incident. Bodies and messages are cut to 200 bytes;
  attributes are not copied, since they often carry request data.

  Skipped records are counted, not stored.
  """

  alias HealCore.Signal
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
    id = resource |> resource_attributes() |> attrs() |> identity()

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
        subject: record_attrs["exception.type"] || record_attrs["event.name"],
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
        subject: ex_attrs["exception.type"] || span["name"],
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
  # here, by the same rules Triage applies to every source.
  defp identity(resource) do
    service = resource["service.name"]
    patient = resource["heals.patient"] || service

    if is_binary(patient) and patient != "" do
      {:ok, patient, Triage.field(service || patient)}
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
