defmodule Healer.Ingest.Limits do
  @moduledoc """
  Bounds on what an ingest body may make the healer build, checked before
  decoding, so a small (or small-once-compressed) request can't force a large
  allocation:

    * **JSON:** at most #{32} levels of nesting and #{100_000} values
      (objects, arrays, and the items in them), and number literals of at
      most #{64} characters (so `Jason` never builds a huge integer, which
      costs time quadratic in its digits), counted by one pass over the
      bytes before `Jason` builds anything. Also used for Alertmanager bodies
      (`decode!/1` is the `Plug.Parsers` JSON decoder).
    * **OTLP protobuf:** at most #{10_000} resources, scopes and records
      (log records, spans, metrics and data points) together, at most #{100_000} message elements of any kind (attributes,
      events, links, nested array and kvlist values included, and every field
      the schema doesn't know, which the decoder keeps one by one) and #{32}
      levels of nesting, all counted on the wire before the request is
      decoded. The two totals are shared between the request's resources:
      when it holds more, the smallest resources keep all they hold and the
      largest are cut to one level, their records past it left out and
      counted, so one app behind a shared collector can't use them up and
      have the other apps' records refused with its own. A message field that isn't repeated (a resource, scope,
      status, attribute value, array or kvlist) may appear once per message:
      the decoder merges repeats into one another, which costs time quadratic
      in their number, and no OTLP encoder sends one twice. A resource,
      scope or record (a log record, span, metric or data point) that nests
      deeper, or holds more than #{10_000} elements of its own, or a string
      that isn't UTF-8 or a field the decoder refuses (a known field with
      the wrong wire type, a bad field number, a packed run cut short), is
      left out and counted, and the rest of the request is kept: one app's
      record in a collector's batch doesn't refuse the other apps' records
      with it.

  The inflated size of a gzip body is bounded too (`Healer.Ingest.Body`).
  """

  @max_depth 32
  @max_values 100_000
  @max_otlp_items 10_000
  @max_record_elements 10_000
  @max_number 64

  @doc "Decodes JSON within the bounds; raises like `Jason.decode!/1` otherwise."
  @spec decode!(binary()) :: term()
  def decode!(body) do
    case check_json(body) do
      :ok -> Jason.decode!(body)
      {:error, why} -> raise Plug.BadRequestError, message: why
    end
  end

  @doc "Decodes JSON within the bounds."
  @spec decode_json(binary()) :: {:ok, term()} | {:error, String.t()}
  def decode_json(body) do
    with :ok <- check_json(body) do
      case Jason.decode(body) do
        {:ok, v} -> {:ok, v}
        {:error, _} -> {:error, "invalid JSON"}
      end
    end
  end

  @doc """
  Checks nesting depth, value count and the length of number literals (at
  most #{@max_number} characters) of a JSON text without decoding it.
  """
  @spec check_json(binary(), pos_integer(), pos_integer()) :: :ok | {:error, String.t()}
  def check_json(body, max_depth \\ @max_depth, max_values \\ @max_values),
    do: scan(body, 0, 0, max_depth, max_values)

  defp scan(_rest, depth, _v, md, _mv) when depth > md,
    do: {:error, "JSON nested deeper than #{md}"}

  defp scan(_rest, _d, values, _md, mv) when values > mv,
    do: {:error, "JSON has more than #{mv} values"}

  defp scan(<<>>, _depth, _values, _md, _mv), do: :ok
  defp scan(<<?", rest::binary>>, d, v, md, mv), do: string(rest, d, v + 1, md, mv)

  defp scan(<<c, rest::binary>>, d, v, md, mv) when c in [?{, ?[],
    do: scan(rest, d + 1, v + 1, md, mv)

  defp scan(<<c, rest::binary>>, d, v, md, mv) when c in [?}, ?]],
    do: scan(rest, max(d - 1, 0), v, md, mv)

  defp scan(<<?,, rest::binary>>, d, v, md, mv), do: scan(rest, d, v + 1, md, mv)

  defp scan(<<c, rest::binary>>, d, v, md, mv) when c in ?0..?9 or c == ?-,
    do: number(rest, 1, d, v, md, mv)

  defp scan(<<_, rest::binary>>, d, v, md, mv), do: scan(rest, d, v, md, mv)

  # A number literal outside a string: its digits, sign, point and exponent.
  defp number(_rest, len, _d, _v, _md, _mv) when len > @max_number,
    do: {:error, "JSON number longer than #{@max_number} characters"}

  defp number(<<c, rest::binary>>, len, d, v, md, mv) when c in ?0..?9 or c in ~c"+-.eE",
    do: number(rest, len + 1, d, v, md, mv)

  defp number(rest, _len, d, v, md, mv), do: scan(rest, d, v, md, mv)

  defp string(<<?\\, _, rest::binary>>, d, v, md, mv), do: string(rest, d, v, md, mv)
  defp string(<<?", rest::binary>>, d, v, md, mv), do: scan(rest, d, v, md, mv)
  defp string(<<_, rest::binary>>, d, v, md, mv), do: string(rest, d, v, md, mv)
  defp string(<<>>, _d, _v, _md, _mv), do: :ok

  # Resources, scopes and records: the request's top-level items. The walk
  # itself (singular message fields once, elements, depth) is
  # `HealProtocol.WireCheck`, with the schema from the generated modules.
  @roots %{
    logs: Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest,
    traces: Opentelemetry.Proto.Collector.Trace.V1.ExportTraceServiceRequest,
    metrics: Opentelemetry.Proto.Collector.Metrics.V1.ExportMetricsServiceRequest
  }

  @items [
    Opentelemetry.Proto.Logs.V1.ResourceLogs,
    Opentelemetry.Proto.Trace.V1.ResourceSpans,
    Opentelemetry.Proto.Logs.V1.ScopeLogs,
    Opentelemetry.Proto.Trace.V1.ScopeSpans,
    Opentelemetry.Proto.Logs.V1.LogRecord,
    Opentelemetry.Proto.Trace.V1.Span,
    Opentelemetry.Proto.Metrics.V1.ResourceMetrics,
    Opentelemetry.Proto.Metrics.V1.ScopeMetrics,
    Opentelemetry.Proto.Metrics.V1.Metric,
    Opentelemetry.Proto.Metrics.V1.NumberDataPoint,
    Opentelemetry.Proto.Metrics.V1.HistogramDataPoint,
    Opentelemetry.Proto.Metrics.V1.ExponentialHistogramDataPoint,
    Opentelemetry.Proto.Metrics.V1.SummaryDataPoint
  ]

  @doc """
  Checks an OTLP export request (`:logs`, `:traces` or `:metrics`) on the
  wire, before it is decoded: at most `max_items` resources, scopes and
  records (log records, spans, metrics and their data points) together
  (default #{@max_otlp_items}), at most `max_elements` message elements of
  any kind at any depth (default #{@max_values}), and at most `max_depth`
  levels of nesting (default #{@max_depth}). A resource, scope or record
  nesting deeper, holding more than `max_record_elements` elements of its
  own (default #{@max_record_elements}), a string that isn't UTF-8 or a
  field the decoder refuses (`HealProtocol.WireCheck`), or
  past its resource's share of the totals, is left out: `{:ok, body,
  skipped}` gives the request without them, to decode. `:error` when it
  isn't valid protobuf.
  """
  @spec check_otlp(:logs | :traces | :metrics, binary(), keyword()) ::
          {:ok, binary(), non_neg_integer()} | {:error, String.t()} | :error
  def check_otlp(kind, body, opts \\ []) when kind in [:logs, :traces, :metrics] do
    result =
      HealProtocol.WireCheck.measure(@roots[kind], body,
        items: {@items, Keyword.get(opts, :max_items, @max_otlp_items)},
        max_elements: Keyword.get(opts, :max_elements, @max_values),
        max_depth: Keyword.get(opts, :max_depth, @max_depth),
        skip: @items,
        max_item_elements: Keyword.get(opts, :max_record_elements, @max_record_elements),
        share: true,
        utf8: true,
        label: "OTLP request"
      )

    case result do
      {:ok, %{bin: bin, skipped: skipped}} -> {:ok, bin, skipped}
      other -> other
    end
  end
end
