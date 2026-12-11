defmodule Healer.Ingest.OTLPProto do
  @moduledoc """
  OTLP/HTTP with protobuf encoding, the OTLP default. Decodes an export
  request and converts it to the OTLP JSON shape (camelCase names, enum
  numbers, 64-bit times as strings, ids as hex), so `Healer.Ingest.OTLP`
  holds the one set of rules for both encodings.

  Messages are generated from the vendored opentelemetry-proto
  (`protocol/third_party/opentelemetry-proto`).
  """

  alias Opentelemetry.Proto.Collector.Logs.V1.{
    ExportLogsPartialSuccess,
    ExportLogsServiceRequest,
    ExportLogsServiceResponse
  }

  alias Opentelemetry.Proto.Collector.Metrics.V1.{
    ExportMetricsPartialSuccess,
    ExportMetricsServiceRequest,
    ExportMetricsServiceResponse
  }

  alias Opentelemetry.Proto.Collector.Trace.V1.{
    ExportTracePartialSuccess,
    ExportTraceServiceRequest,
    ExportTraceServiceResponse
  }

  @type kind :: :logs | :traces | :metrics

  @doc "The export request in `body`, as OTLP JSON, or `:error` if it isn't one."
  @spec decode(kind(), binary()) :: {:ok, map()} | :error
  def decode(:logs, body),
    do: to_json(ExportLogsServiceRequest, body, "resourceLogs", "scopeLogs", "logRecords")

  def decode(:traces, body),
    do: to_json(ExportTraceServiceRequest, body, "resourceSpans", "scopeSpans", "spans")

  # Metrics carry no trace or span ids outside exemplars, which are never read.
  def decode(:metrics, body),
    do: to_json(ExportMetricsServiceRequest, body, "resourceMetrics", "scopeMetrics", "metrics")

  @doc "The export response, with `partial_success` when anything was rejected."
  @spec response(kind(), non_neg_integer()) :: binary()
  def response(:logs, rejected) do
    partial =
      if rejected > 0,
        do: %ExportLogsPartialSuccess{
          rejected_log_records: rejected,
          error_message: message(rejected)
        }

    ExportLogsServiceResponse.encode(%ExportLogsServiceResponse{partial_success: partial})
  end

  def response(:traces, rejected) do
    partial =
      if rejected > 0,
        do: %ExportTracePartialSuccess{rejected_spans: rejected, error_message: message(rejected)}

    ExportTraceServiceResponse.encode(%ExportTraceServiceResponse{partial_success: partial})
  end

  def response(:metrics, rejected) do
    partial =
      if rejected > 0,
        do: %ExportMetricsPartialSuccess{
          rejected_data_points: rejected,
          error_message: message(rejected)
        }

    ExportMetricsServiceResponse.encode(%ExportMetricsServiceResponse{partial_success: partial})
  end

  defp message(n), do: "#{n} could not be stored"

  defp to_json(module, body, resources, scopes, items) do
    json =
      body
      |> module.decode()
      |> Protobuf.JSON.to_encodable(use_enum_numbers: true)
      |> elem(1)
      |> hex_ids(resources, scopes, items)

    {:ok, json}
  rescue
    _ -> :error
  end

  # Protobuf's JSON mapping writes bytes as base64; OTLP JSON uses hex for
  # trace and span ids.
  defp hex_ids(json, resources, scopes, items),
    do: update_path(json, [resources, scopes, items], &hex_item/1)

  defp hex_item(item) do
    Enum.reduce(["traceId", "spanId", "parentSpanId"], item, fn key, acc ->
      case acc do
        %{^key => b64} when is_binary(b64) -> Map.put(acc, key, hex(b64))
        _ -> acc
      end
    end)
  end

  defp update_path(map, [key], fun), do: update_list(map, key, fun)
  defp update_path(map, [key | rest], fun), do: update_list(map, key, &update_path(&1, rest, fun))

  defp update_list(map, key, fun) do
    case map do
      %{^key => list} when is_list(list) -> Map.put(map, key, Enum.map(list, fun))
      _ -> map
    end
  end

  defp hex(b64) do
    case Base.decode64(b64) do
      {:ok, raw} -> Base.encode16(raw, case: :lower)
      :error -> b64
    end
  end
end
