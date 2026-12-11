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
      together, counted on the wire before the request is decoded.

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

  @doc """
  Counts an OTLP export request's resources, scopes and records (field 1 of
  the request, field 2 of each resource, field 2 of each scope, for logs and
  traces alike) on the wire. `:ok` within the bound.
  """
  @spec check_otlp(binary(), pos_integer()) :: :ok | {:error, String.t()} | :error
  def check_otlp(body, max \\ @max_otlp_items) do
    case count(body, [1, 2, 2], max) do
      n when is_integer(n) and n <= max -> :ok
      n when is_integer(n) -> {:error, "OTLP request has more than #{max} items"}
      :error -> :error
    end
  end

  # Items along the path of field numbers: every length-delimited field with
  # the path's head counts, and its body is counted with the rest of the path.
  defp count(_bin, [], _max), do: 0
  defp count(bin, path, max), do: fields(bin, path, max, 0)

  defp fields(<<>>, _path, _max, n), do: n
  defp fields(_bin, _path, max, n) when n > max, do: n

  defp fields(bin, [field | rest] = path, max, n) do
    with {key, bin} <- varint(bin),
         {:ok, inner, bin} <- skip(key &&& 7, bin) do
      if key >>> 3 == field and (key &&& 7) == 2,
        do: nested(count(inner, rest, max - n), bin, path, max, n),
        else: fields(bin, path, max, n)
    else
      _ -> :error
    end
  end

  defp nested(:error, _bin, _path, _max, _n), do: :error
  defp nested(m, bin, path, max, n), do: fields(bin, path, max, n + 1 + m)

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
