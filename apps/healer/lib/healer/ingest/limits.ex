defmodule Healer.Ingest.Limits do
  @moduledoc """
  Bounds on what an ingest body may make the healer build, checked before
  decoding, so a small (or small-once-compressed) request can't force a large
  allocation:

    * **JSON:** at most #{32} levels of nesting and #{100_000} values
      (objects, arrays, and the items in them), counted by one pass over the
      bytes before `Jason` builds anything. Also used for Alertmanager bodies
      (`decode!/1` is the `Plug.Parsers` JSON decoder).
    * **OTLP protobuf:** at most #{10_000} resources, scopes and records
      together, at most #{100_000} message elements of any kind (attributes,
      events, links, nested array and kvlist values included) and #{32}
      levels of nesting, all counted on the wire before the request is
      decoded.

  The inflated size of a gzip body is bounded too (`Healer.Ingest.Body`).
  """

  import Bitwise

  @max_depth 32
  @max_values 100_000
  @max_otlp_items 10_000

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

  @doc "Checks nesting depth and value count of a JSON text without decoding it."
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
  defp scan(<<_, rest::binary>>, d, v, md, mv), do: scan(rest, d, v, md, mv)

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

  defp walk(<<>>, _type, _depth, counts, _lim), do: {:ok, counts}

  defp walk(bin, type, depth, counts, lim) do
    with {key, bin} <- varint(bin),
         {:ok, inner, bin} <- skip(key &&& 7, bin),
         {:ok, counts} <-
           field(Map.get(@schema[type], key >>> 3), key &&& 7, inner, depth, counts, lim) do
      walk(bin, type, depth, counts, lim)
    end
  end

  defp field(nil, _wire, _inner, _depth, counts, _lim), do: {:ok, counts}
  defp field(_child, wire, _inner, _depth, counts, _lim) when wire != 2, do: {:ok, counts}

  defp field(child, 2, inner, depth, {items, elements}, lim) do
    items = if child in @items, do: items + 1, else: items
    elements = elements + 1

    cond do
      items > lim.items -> {:error, "OTLP request has more than #{lim.items} items"}
      elements > lim.elements -> {:error, "OTLP request has more than #{lim.elements} elements"}
      child == :leaf -> {:ok, {items, elements}}
      depth + 1 > lim.depth -> {:error, "OTLP request nested deeper than #{lim.depth}"}
      true -> walk(inner, child, depth + 1, {items, elements}, lim)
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
