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
      together, at most #{100_000} message elements of any kind (attributes,
      events, links, nested array and kvlist values included, and every field
      the schema doesn't know, which the decoder keeps one by one) and #{32}
      levels of nesting, all counted on the wire before the request is
      decoded. A message field that isn't repeated (a resource, scope,
      status, attribute value, array or kvlist) may appear once per message:
      the decoder merges repeats into one another, which costs time quadratic
      in their number, and no OTLP encoder sends one twice.

  The inflated size of a gzip body is bounded too (`Healer.Ingest.Body`).
  """

  import Bitwise

  @max_depth 32
  @max_values 100_000
  @max_otlp_items 10_000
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

  # The message-typed fields of OTLP logs and traces export requests, by
  # message: field number => the message it holds (:leaf for a repeated
  # string that is counted but not walked). Every element of these at every
  # depth counts against one budget, so attributes, events, links and nested
  # array/kvlist values are bounded as well as records.
  @schema %{
    logs: %{1 => :resource_logs},
    traces: %{1 => :resource_spans},
    resource_logs: %{1 => :resource, 2 => :scope_logs},
    resource_spans: %{1 => :resource, 2 => :scope_spans},
    resource: %{1 => :key_value, 3 => :entity_ref},
    entity_ref: %{3 => :leaf, 4 => :leaf},
    scope_logs: %{1 => :scope, 2 => :log_record},
    scope_spans: %{1 => :scope, 2 => :span},
    scope: %{3 => :key_value},
    log_record: %{5 => :any_value, 6 => :key_value},
    span: %{9 => :key_value, 11 => :event, 13 => :link, 15 => :status},
    event: %{3 => :key_value},
    link: %{4 => :key_value},
    status: %{},
    key_value: %{2 => :any_value},
    any_value: %{5 => :array_value, 6 => :kvlist_value},
    array_value: %{1 => :any_value},
    kvlist_value: %{1 => :key_value}
  }

  # The field numbers each message knows, from the generated modules. Any other
  # field, of any wire type, is kept by the decoder (`__unknown_fields__`), one
  # entry each, so it counts as an element.
  @modules %{
    logs: Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest,
    traces: Opentelemetry.Proto.Collector.Trace.V1.ExportTraceServiceRequest,
    resource_logs: Opentelemetry.Proto.Logs.V1.ResourceLogs,
    resource_spans: Opentelemetry.Proto.Trace.V1.ResourceSpans,
    resource: Opentelemetry.Proto.Resource.V1.Resource,
    entity_ref: Opentelemetry.Proto.Common.V1.EntityRef,
    scope_logs: Opentelemetry.Proto.Logs.V1.ScopeLogs,
    scope_spans: Opentelemetry.Proto.Trace.V1.ScopeSpans,
    scope: Opentelemetry.Proto.Common.V1.InstrumentationScope,
    log_record: Opentelemetry.Proto.Logs.V1.LogRecord,
    span: Opentelemetry.Proto.Trace.V1.Span,
    event: Opentelemetry.Proto.Trace.V1.Span.Event,
    link: Opentelemetry.Proto.Trace.V1.Span.Link,
    status: Opentelemetry.Proto.Trace.V1.Status,
    key_value: Opentelemetry.Proto.Common.V1.KeyValue,
    any_value: Opentelemetry.Proto.Common.V1.AnyValue,
    array_value: Opentelemetry.Proto.Common.V1.ArrayValue,
    kvlist_value: Opentelemetry.Proto.Common.V1.KeyValueList
  }

  @known Map.new(@modules, fn {type, mod} ->
           {type, mod.__message_props__().field_props |> Map.keys() |> MapSet.new()}
         end)

  # The message fields each message holds at most once (not repeated). The
  # decoder merges a repeat into the one before, concatenating every repeated
  # field inside, so N repeats cost N^2 work; the walk refuses a second one.
  @singular Map.new(@modules, fn {type, mod} ->
              singular =
                for {num, %{embedded?: true, repeated?: false}} <-
                      mod.__message_props__().field_props,
                    into: MapSet.new(),
                    do: num

              {type, singular}
            end)

  # Resources, scopes and records: the request's top-level items.
  @items [:resource_logs, :resource_spans, :scope_logs, :scope_spans, :log_record, :span]

  @doc """
  Checks an OTLP export request (`:logs` or `:traces`) on the wire, before it
  is decoded: at most `max_items` resources, scopes and records together
  (default #{@max_otlp_items}), at most `max_elements` message elements of
  any kind at any depth (default #{@max_values}), and at most `max_depth`
  levels of nesting (default #{@max_depth}). `:error` when it isn't valid
  protobuf.
  """
  @spec check_otlp(:logs | :traces, binary(), keyword()) :: :ok | {:error, String.t()} | :error
  def check_otlp(kind, body, opts \\ []) when kind in [:logs, :traces] do
    lim = %{
      items: Keyword.get(opts, :max_items, @max_otlp_items),
      elements: Keyword.get(opts, :max_elements, @max_values),
      depth: Keyword.get(opts, :max_depth, @max_depth)
    }

    case walk(body, kind, 0, {0, 0}, lim) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  defp walk(bin, type, depth, counts, lim), do: walk(bin, type, depth, counts, lim, [])

  defp walk(<<>>, _type, _depth, counts, _lim, _seen), do: {:ok, counts}

  defp walk(bin, type, depth, counts, lim, seen) do
    with {key, bin} <- varint(bin),
         {:ok, inner, bin} <- skip(key &&& 7, bin),
         {:ok, seen} <- once(type, key, seen),
         {:ok, counts} <-
           field(child(type, key >>> 3), key &&& 7, inner, depth, counts, lim) do
      walk(bin, type, depth, counts, lim, seen)
    end
  end

  # A singular message field seen a second time in the same message. Sent
  # with another wire type it isn't merged (it counts as unknown, below).
  defp once(type, key, seen) do
    number = key >>> 3

    cond do
      (key &&& 7) != 2 or not MapSet.member?(@singular[type], number) -> {:ok, seen}
      number in seen -> {:error, "OTLP request repeats a singular field (#{number}) in a message"}
      true -> {:ok, [number | seen]}
    end
  end

  # What a field holds: a message to walk (or a :leaf), a known scalar, or a
  # field this message doesn't know.
  defp child(type, number) do
    case @schema[type] do
      %{^number => child} -> child
      _ -> if MapSet.member?(@known[type], number), do: :scalar, else: :unknown
    end
  end

  # A known scalar replaces the last one; it doesn't add up.
  defp field(:scalar, _wire, _inner, _depth, counts, _lim), do: {:ok, counts}

  # An unknown field, or a message field sent with another wire type: one
  # element, not walked.
  defp field(child, wire, _inner, _depth, counts, lim) when child == :unknown or wire != 2,
    do: count(:unknown, counts, lim)

  defp field(child, 2, inner, depth, counts, lim) do
    with {:ok, counts} <- count(child, counts, lim) do
      cond do
        child == :leaf -> {:ok, counts}
        depth + 1 > lim.depth -> {:error, "OTLP request nested deeper than #{lim.depth}"}
        true -> walk(inner, child, depth + 1, counts, lim)
      end
    end
  end

  defp count(child, {items, elements}, lim) do
    items = if child in @items, do: items + 1, else: items
    elements = elements + 1

    cond do
      items > lim.items -> {:error, "OTLP request has more than #{lim.items} items"}
      elements > lim.elements -> {:error, "OTLP request has more than #{lim.elements} elements"}
      true -> {:ok, {items, elements}}
    end
  end

  defp skip(0, bin), do: with({_, rest} <- varint(bin), do: {:ok, <<>>, rest})
  defp skip(1, <<_::64, rest::binary>>), do: {:ok, <<>>, rest}
  defp skip(5, <<_::32, rest::binary>>), do: {:ok, <<>>, rest}

  defp skip(2, bin) do
    with {len, rest} <- varint(bin),
         <<inner::binary-size(^len), rest::binary>> <- rest,
         do: {:ok, inner, rest},
         else: (_ -> :error)
  end

  defp skip(_, _), do: :error

  defp varint(bin, shift \\ 0, acc \\ 0)
  defp varint(_bin, shift, _acc) when shift > 63, do: :error
  defp varint(<<1::1, b::7, rest::binary>>, s, acc), do: varint(rest, s + 7, acc ||| b <<< s)
  defp varint(<<0::1, b::7, rest::binary>>, s, acc), do: {acc ||| b <<< s, rest}
  defp varint(_, _, _), do: :error
end
