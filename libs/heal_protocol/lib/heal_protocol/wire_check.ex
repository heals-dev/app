defmodule HealProtocol.WireCheck do
  @moduledoc """
  Checks a protobuf message on the wire, before it is decoded, against bounds
  on what decoding it would cost:

    * **Singular message fields once.** A message field that isn't repeated
      (oneof members included) may appear at most once in each message. The
      `protobuf` decoder merges a repeat into the one before it, concatenating
      every repeated field inside with `++`, so N repeats cost N^2 work: a
      message of a few MiB can hold a scheduler for minutes. No encoder sends
      one twice, so the walk refuses the second.
    * **Elements.** Every element the decoder builds one by one counts against
      `:max_elements`: each occurrence of a message field, of a repeated field
      and of a field the schema doesn't know (the decoder keeps those one by
      one in `__unknown_fields__`). A known scalar that isn't repeated replaces
      the one before, so it doesn't count. A packed run of a repeated scalar
      counts each value in it: its bytes over 8 or 4 for fixed-width types,
      its varints (the bytes that end one) otherwise.
    * **Depth.** Message fields nest at most `:max_depth` levels.
    * **Items** (optional). With `items: {modules, max}`, at most `max`
      messages of the given types in all.

  The schema comes from the generated modules (`__message_props__/0`), so any
  generated message can be checked; what each module holds is worked out once
  and cached.
  """

  import Bitwise

  @max_depth 32
  @max_elements 100_000

  @type result :: :ok | {:error, String.t()} | :error

  @doc "The default `:max_elements`."
  @spec max_elements() :: pos_integer()
  def max_elements, do: @max_elements

  @doc """
  Walks `bin` as a `module` message. `:ok` within the bounds, `{:error, why}`
  past one (`why` starts with `:label`, default "message"), `:error` when it
  isn't valid protobuf.

  Options: `:max_elements` (default #{@max_elements}), `:max_depth` (default
  #{@max_depth}), `:items` (`{[module], max}`, none by default) and `:label`.
  """
  @spec check(module(), binary(), keyword()) :: result()
  def check(module, bin, opts \\ []) do
    case measure(module, bin, opts) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  @doc "Like `check/3`, but within the bounds says how many elements and items it counted."
  @spec measure(module(), binary(), keyword()) ::
          {:ok, %{elements: non_neg_integer(), items: non_neg_integer()}}
          | {:error, String.t()}
          | :error
  def measure(module, bin, opts \\ []) when is_atom(module) and is_binary(bin) do
    {item_types, max_items} = Keyword.get(opts, :items, {[], :infinity})

    lim = %{
      elements: Keyword.get(opts, :max_elements, @max_elements),
      depth: Keyword.get(opts, :max_depth, @max_depth),
      items: max_items,
      item_types: item_types,
      label: Keyword.get(opts, :label, "message")
    }

    case walk(bin, module, 0, {0, 0}, lim) do
      {:ok, {items, elements}} -> {:ok, %{elements: elements, items: items}}
      other -> other
    end
  end

  # What a message holds, by field number: the module of a message field (map
  # entries included), {:leaf, packing} for a repeated field that isn't a
  # message (packing: how a packed run's values are counted, 8 or 4 bytes
  # each, :varint, or :none for strings and bytes, which aren't packed), or
  # :scalar; and the numbers of its singular message fields.
  @doc false
  @spec shape(module()) ::
          {%{non_neg_integer() => module() | {:leaf, 4 | 8 | :varint | :none} | :scalar},
           MapSet.t()}
  def shape(module) do
    key = {__MODULE__, module}

    case :persistent_term.get(key, nil) do
      nil ->
        shape = build_shape(module)
        :persistent_term.put(key, shape)
        shape

      shape ->
        shape
    end
  end

  defp build_shape(module) do
    props = module.__message_props__().field_props

    fields =
      Map.new(props, fn
        {num, %{embedded?: true, type: type}} -> {num, type}
        {num, %{repeated?: true, type: type}} -> {num, {:leaf, packing(type)}}
        {num, _} -> {num, :scalar}
      end)

    # A map field is repeated on the wire (one entry each), though its props
    # don't say so.
    singular =
      for {num, %{embedded?: true, repeated?: false, map?: false}} <- props,
          into: MapSet.new(),
          do: num

    {fields, singular}
  end

  defp packing(type) when type in [:fixed64, :sfixed64, :double], do: 8
  defp packing(type) when type in [:fixed32, :sfixed32, :float], do: 4
  defp packing(type) when type in [:string, :bytes], do: :none
  defp packing(_varint), do: :varint

  defp walk(bin, type, depth, counts, lim), do: walk(bin, shape(type), depth, counts, lim, [])

  defp walk(<<>>, _shape, _depth, counts, _lim, _seen), do: {:ok, counts}

  defp walk(bin, {fields, singular} = shape, depth, counts, lim, seen) do
    with {key, bin} <- varint(bin),
         {:ok, inner, bin} <- skip(key &&& 7, bin),
         {:ok, seen} <- once(singular, key, seen, lim),
         {:ok, counts} <-
           field(Map.get(fields, key >>> 3, :unknown), key &&& 7, inner, depth, counts, lim) do
      walk(bin, shape, depth, counts, lim, seen)
    end
  end

  # A singular message field seen a second time in the same message. Sent
  # with another wire type it isn't merged (it counts as unknown, below).
  defp once(singular, key, seen, lim) do
    number = key >>> 3

    cond do
      (key &&& 7) != 2 or not MapSet.member?(singular, number) ->
        {:ok, seen}

      number in seen ->
        {:error, "#{lim.label} repeats a singular field (#{number}) in a message"}

      true ->
        {:ok, [number | seen]}
    end
  end

  # A known scalar replaces the last one; it doesn't add up.
  defp field(:scalar, _wire, _inner, _depth, counts, _lim), do: {:ok, counts}

  # A repeated scalar: one element, or as many as a packed run holds (the
  # decoder builds a list cell for each).
  defp field({:leaf, packing}, 2, inner, _depth, counts, lim) when packing != :none,
    do: count(:leaf, packed(packing, inner), counts, lim)

  defp field({:leaf, _packing}, _wire, _inner, _depth, counts, lim), do: count(:leaf, counts, lim)

  # An unknown field, or a message field sent with another wire type: one
  # element, not walked.
  defp field(child, wire, _inner, _depth, counts, lim) when child == :unknown or wire != 2,
    do: count(:unknown, counts, lim)

  defp field(child, 2, inner, depth, counts, lim) do
    with {:ok, counts} <- count(child, counts, lim) do
      if depth + 1 > lim.depth,
        do: {:error, "#{lim.label} nested deeper than #{lim.depth}"},
        else: walk(inner, child, depth + 1, counts, lim)
    end
  end

  # The values in a packed run. A trailing partial value is not counted:
  # the decoder refuses the run.
  defp packed(:varint, inner), do: byte_size(inner) - count_continued(inner, 0)
  defp packed(width, inner), do: div(byte_size(inner), width)

  # Bytes with the continuation bit set: every byte but the last of a varint.
  defp count_continued(<<1::1, _::7, rest::binary>>, n), do: count_continued(rest, n + 1)
  defp count_continued(<<0::1, _::7, rest::binary>>, n), do: count_continued(rest, n)
  defp count_continued(<<>>, n), do: n

  defp count(child, counts, lim), do: count(child, 1, counts, lim)

  defp count(child, n, {items, elements}, lim) do
    items = if child in lim.item_types, do: items + 1, else: items
    elements = elements + n

    cond do
      items > lim.items -> {:error, "#{lim.label} has more than #{lim.items} items"}
      elements > lim.elements -> {:error, "#{lim.label} has more than #{lim.elements} elements"}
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
