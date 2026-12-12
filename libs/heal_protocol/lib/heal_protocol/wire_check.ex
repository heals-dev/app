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
    * **Skipping** (optional). With `skip: modules`, a message of one of
      those types that nests too deep, or holds more than
      `:max_item_elements` elements of its own (those of a skippable
      message inside it not counted), is left out and counted instead of
      refusing the whole: the innermost such message around the fault goes.
      What is left out counts toward no bound, and `measure/3` returns the
      message without it (`bin:`), to be decoded in place of the original.
      A repeated singular field and malformed protobuf still refuse the
      whole; so do the totals, unless `:share` is given.
    * **Shares** (optional, with `:skip`). With `share: true`, the totals
      (`:max_elements`, `:items`) don't refuse the whole: when the message
      holds more, they are shared out between the groups of fields of the
      top-level message so that the smallest groups get all they need and
      the largest are cut to one level, and each group's share is shared
      out the same way between its own fields; what is past a field's share
      is left out like a message past a bound (the innermost skippable
      message that passes it). `:group` is a function of a top-level
      field's bytes that names its group (in OTLP, a resource's patient);
      without it each field is a group of its own. One patient's resources
      in a collector's batch thus can't use up the totals the others need,
      however many resources it sends, nor have the others' records
      refused with its own: no total refuses the whole, however far one
      group passes it. It costs a second walk, only when the totals are
      passed; each walk is linear in the message, and the first notes what
      each top-level field holds (by group, one count for each distinct
      size). It notes no more groups on their own than the smaller total,
      and those after them as one group: past that many, a total shared
      out between them leaves each nothing anyway (when each top-level
      field counts toward it, as OTLP's resources do).
    * **UTF-8** (optional). With `utf8: true`, a `string` field that isn't
      valid UTF-8 (which the decoder refuses, with the whole message) is a
      fault like a message nested too deep: with `:skip`, the innermost
      skippable message around it is left out.
    * **What the decoder refuses.** A known field sent with a wire type its
      type can't have, a field number of 0 or past 2^29 - 1, a tag longer
      than 5 bytes, and a packed run that ends inside a value make the
      decoder refuse the whole message: each is a fault like a message
      nested too deep, so with `:skip` only the innermost skippable message
      around it is left out. So is an enum value that is negative as an
      int32 and not one of the enum's own (the decoder's `key/1` has no
      clause for it), single, unpacked or packed.

  The schema comes from the generated modules (`__message_props__/0`), so any
  generated message can be checked; what each module holds is worked out once
  and cached.
  """

  import Bitwise

  @max_depth 32
  @max_elements 100_000

  # With `:share`, the groups past those the first walk notes on their own.
  @more {__MODULE__, :more}

  # Counts are {items, elements, local, skipped, group, needs}: see walk/5.
  @counts {0, 0, nil, 0, nil, nil}

  @type result :: :ok | {:error, String.t()} | :error

  @doc "The default `:max_elements`."
  @spec max_elements() :: pos_integer()
  def max_elements, do: @max_elements

  @doc """
  Folds `fun` over the length-delimited fields of the message in `bin`
  (`fun.(field_number, bytes, acc)`), without decoding anything; fields of
  other wire types are passed over. `:error` when `bin` isn't valid
  protobuf. For a `:group` function, which sees a field before it is
  walked.
  """
  @spec delimited(binary(), acc, (non_neg_integer(), binary(), acc -> acc)) :: acc | :error
        when acc: term()
  def delimited(<<>>, acc, _fun), do: acc

  def delimited(bin, acc, fun) when is_binary(bin) do
    with {key, after_key} <- varint(bin),
         {:ok, inner, rest} <- skip(key &&& 7, after_key) do
      acc = if (key &&& 7) == 2, do: fun.(key >>> 3, inner, acc), else: acc
      delimited(rest, acc, fun)
    end
  end

  @doc """
  Walks `bin` as a `module` message. `:ok` within the bounds, `{:error, why}`
  past one (`why` starts with `:label`, default "message"), `:error` when it
  isn't valid protobuf.

  Options: `:max_elements` (default #{@max_elements}), `:max_depth` (default
  #{@max_depth}), `:items` (`{[module], max}`, none by default), `:skip` and
  `:max_item_elements`, `:share` and `:group`, `:utf8` (see the module doc)
  and `:label`.
  """
  @spec check(module(), binary(), keyword()) :: result()
  def check(module, bin, opts \\ []) do
    case measure(module, bin, opts) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  @doc """
  Like `check/3`, but within the bounds says how many elements and items it
  counted, how many messages it left out (`skipped:`, with the `:skip`
  option) and the message without them (`bin:`, `bin` itself when nothing
  was left out).
  """
  @spec measure(module(), binary(), keyword()) ::
          {:ok,
           %{
             elements: non_neg_integer(),
             items: non_neg_integer(),
             skipped: non_neg_integer(),
             bin: binary()
           }}
          | {:error, String.t()}
          | :error
  def measure(module, bin, opts \\ []) when is_atom(module) and is_binary(bin) do
    {item_types, max_items} = Keyword.get(opts, :items, {[], :infinity})

    lim = %{
      elements: Keyword.get(opts, :max_elements, @max_elements),
      depth: Keyword.get(opts, :max_depth, @max_depth),
      items: max_items,
      item_types: item_types,
      skip: MapSet.new(Keyword.get(opts, :skip, [])),
      item_elements: Keyword.get(opts, :max_item_elements, :infinity),
      utf8: Keyword.get(opts, :utf8, false),
      share: nil,
      group: Keyword.get(opts, :group),
      groups: nil,
      label: Keyword.get(opts, :label, "message")
    }

    if Keyword.get(opts, :share, false),
      do: shared(bin, module, lim),
      else: result(walk(bin, module, 0, @counts, lim), bin)
  end

  # First walked without the totals, noting what each top-level field
  # holds (`needs`: for each group, how many of its fields hold each
  # {items, elements}); when that passes a total, walked again with each
  # field's share of it (`shares/2`). The first walk has no total to stop
  # at, so one group past it many times over is levelled like any other,
  # not a reason to refuse the others' fields with its own. It notes at
  # most as many groups on their own as the smaller total allows (`groups`,
  # an integer: the elements are always bounded), and those after as one
  # (`@more`), so what it keeps doesn't grow with the names a sender makes
  # up. Each group noted holds at least one element, so past that many
  # groups the elements shared out leave each nothing anyway; so do the
  # items, when each top-level field is one (OTLP's resources are).
  # Otherwise the groups noted as one share one level between them.
  defp shared(bin, module, lim) do
    first = %{
      lim
      | items: :infinity,
        elements: :infinity,
        share: :measure,
        groups: min(lim.items, lim.elements)
    }

    case walk(bin, module, 0, put_elem(@counts, 5, %{}), first) do
      {:ok, {items, elements, _, _, _, needs}, _out} = ok ->
        if items <= lim.items and elements <= lim.elements do
          result(ok, bin)
        else
          result(walk(bin, module, 0, @counts, %{lim | share: shares(needs, lim)}), bin)
        end

      other ->
        result(other, bin)
    end
  end

  # Each group's level of items and elements for one of its fields: the
  # totals are levelled between the groups, then each group's part between
  # its own fields, so a group's many fields share its part only. Without
  # `:group` each field is a group of its own, so all of them (noted under
  # `:field`) get the same level: a field's part of it is all it holds.
  defp shares(needs, %{group: nil} = lim) do
    fields = Map.get(needs, :field, %{})

    %{
      field:
        {level(frequencies(fields, 0), lim.items), level(frequencies(fields, 1), lim.elements)}
    }
  end

  defp shares(needs, lim) do
    totals = Map.new(needs, fn {g, fields} -> {g, sum(fields)} end)
    groups = totals |> Map.values() |> Enum.frequencies()
    group_items = level(frequencies(groups, 0), lim.items)
    group_elements = level(frequencies(groups, 1), lim.elements)

    Map.new(needs, fn {g, fields} ->
      {items, elements} = Map.fetch!(totals, g)

      {g,
       {level(frequencies(fields, 0), part(items, group_items)),
        level(frequencies(fields, 1), part(elements, group_elements))}}
    end)
  end

  # `fields` maps an {items, elements} to how many fields hold it.
  defp sum(fields),
    do: Enum.reduce(fields, {0, 0}, fn {{i, e}, n}, {si, se} -> {si + i * n, se + e * n} end)

  defp frequencies(fields, at),
    do:
      Enum.reduce(fields, %{}, fn {need, n}, acc ->
        Map.update(acc, elem(need, at), n, &(&1 + n))
      end)

  defp part(total, :infinity), do: total
  defp part(total, level), do: min(total, level)

  # The most each field may hold so that all of them fit in `max`: the
  # largest level L with the sum of min(need, L) at most max (:infinity
  # when every need fits). `needs` maps a need to how many fields have it.
  defp level(_needs, :infinity), do: :infinity

  defp level(needs, max) do
    needs |> Enum.sort() |> fill(0, needs |> Map.values() |> Enum.sum(), max)
  end

  # below: the needs under the level so far; above: how many fields need more.
  defp fill([], _below, _above, _max), do: :infinity

  defp fill([{need, n} | rest], below, above, max) do
    level = div(max - below, above)
    if level < need, do: level, else: fill(rest, below + need * n, above - n, max)
  end

  defp result(walked, bin) do
    case walked do
      {:ok, {items, elements, _local, skipped, _group, _needs}, out} ->
        out = if out == :same, do: bin, else: IO.iodata_to_binary(out)
        {:ok, %{elements: elements, items: items, skipped: skipped, bin: out}}

      {:local, why} ->
        {:error, why}

      other ->
        other
    end
  end

  # What a message holds, by field number: the module of a message field (map
  # entries included), {:leaf, packing} for a repeated field that isn't a
  # message (packing: how a packed run's values are counted, 8 or 4 bytes
  # each, :varint, or :string and :none for strings and bytes, which aren't
  # packed), :string, or {:scalar, wire} with the wire type its values
  # take, or {:enum, known} for an enum (and {:leaf, {:enum, known}} for a
  # repeated one), with `known` the enum's own negative numbers; and the
  # numbers of its singular message fields.
  @doc false
  @spec shape(module()) ::
          {%{
             non_neg_integer() =>
               module()
               | {:leaf, 4 | 8 | :varint | :string | :none | {:enum, MapSet.t()}}
               | :string
               | {:scalar, 0..5}
               | {:enum, MapSet.t()}
           }, MapSet.t()}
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
        {num, %{repeated?: true, type: {:enum, enum}}} -> {num, {:leaf, {:enum, known(enum)}}}
        {num, %{type: {:enum, enum}}} -> {num, {:enum, known(enum)}}
        {num, %{repeated?: true, type: type}} -> {num, {:leaf, packing(type)}}
        {num, %{type: :string}} -> {num, :string}
        {num, %{wire_type: wire}} -> {num, {:scalar, wire}}
      end)

    # A map field is repeated on the wire (one entry each), though its props
    # don't say so.
    singular =
      for {num, %{embedded?: true, repeated?: false, map?: false}} <- props,
          into: MapSet.new(),
          do: num

    {fields, singular}
  end

  # An enum's own negative numbers, which its key/1 takes.
  defp known(enum) do
    for {number, _props} <- enum.__message_props__().field_props,
        number < 0,
        into: MapSet.new(),
        do: number
  end

  defp packing(type) when type in [:fixed64, :sfixed64, :double], do: 8
  defp packing(type) when type in [:fixed32, :sfixed32, :float], do: 4
  defp packing(:string), do: :string
  defp packing(:bytes), do: :none
  defp packing(_varint), do: :varint

  # Counts are {items, elements, local, skipped, group, needs}: local is
  # the elements of the innermost skippable message being walked (nil
  # outside one); with `:share`, group is the {items, elements} of the
  # top-level field being walked, and needs (first walk only) what each
  # top-level field held, by its group (`shares/2`). A
  # message's walk returns its fields as they are (`:same`) or, once one
  # of them was left out or changed inside, as iodata.
  defp walk(bin, type, depth, counts, lim),
    do: walk(bin, bin, shape(type), depth, counts, lim, [], :same)

  defp walk(<<>>, orig, _shape, _depth, counts, _lim, _seen, out),
    do: {:ok, counts, finish(out, orig)}

  defp walk(bin, orig, {fields, singular} = shape, depth, counts, lim, seen, out) do
    with {key, after_key} <- varint(bin),
         {:ok, inner, rest} <- skip(key &&& 7, after_key),
         :ok <- tag(key, byte_size(bin) - byte_size(after_key), lim),
         {:ok, seen} <- once(singular, key, seen, lim),
         {:ok, counts, change} <-
           top(depth, counts, lim, inner, fn counts, lim ->
             field(Map.get(fields, key >>> 3, :unknown), key &&& 7, inner, depth, counts, lim)
           end) do
      out = keep(out, change, orig, bin, rest, key)
      walk(rest, orig, shape, depth, counts, lim, seen, out)
    end
  end

  # A field number the decoder takes: 1 to 2^29 - 1, in a tag of at most 5
  # bytes.
  defp tag(key, size, lim) do
    if key >>> 3 != 0 and key <= 0xFFFFFFFF and size <= 5,
      do: :ok,
      else: {:local, "#{lim.label} has an invalid field number"}
  end

  # A field of the top-level message, with `:share`: its own counts, and
  # (second walk) its group's share for each of its fields.
  defp top(0, {i, e, l, s, _group, needs}, %{share: share} = lim, field, fun)
       when share != nil do
    key = group(lim, field)
    lim = if share == :measure, do: lim, else: %{lim | share: share_of(share, key)}

    case fun.({i, e, l, s, {0, 0}, needs}, lim) do
      {:ok, {i, e, l, s, group, needs}, change} ->
        {:ok, {i, e, l, s, nil, need(needs, key, group, lim.groups)}, change}

      other ->
        other
    end
  end

  defp top(_depth, counts, lim, _field, fun), do: fun.(counts, lim)

  # The group of a top-level field: `:group` of its bytes, else `:field`
  # for all (see `shares/2`).
  defp group(%{group: nil}, _inner), do: :field
  defp group(%{group: fun}, inner), do: fun.(inner)

  # A group the first walk didn't note on its own is one of those it noted
  # as one, or (holding nothing) gets nothing.
  defp share_of(share, key) do
    case share do
      %{^key => mine} -> mine
      %{@more => theirs} -> theirs
      _ -> {0, 0}
    end
  end

  defp need(nil, _key, _group, _max), do: nil
  defp need(needs, _key, {0, 0}, _max), do: needs

  defp need(needs, key, group, max) do
    key = if is_map_key(needs, key) or map_size(needs) < max, do: key, else: @more

    Map.update(needs, key, %{group => 1}, fn fields -> Map.update(fields, group, 1, &(&1 + 1)) end)
  end

  # The fields kept so far, once one was left out or changed: `{done, from}`,
  # with `done` the iodata up to the run of unchanged fields that starts at
  # offset `from` of the original. A run is one slice, taken when a field
  # after it changes or the message ends, so what is kept grows with the
  # fields left out or changed, never with the fields kept as they are.
  defp keep(out, :same, _orig, _bin, _rest, _key), do: out

  defp keep(out, change, orig, bin, rest, key) do
    {done, from} = if out == :same, do: {[], 0}, else: out
    at = byte_size(orig) - byte_size(bin)
    # No empty slice between two fields left out in a row.
    done = if at > from, do: [done | binary_part(orig, from, at - from)], else: done

    done =
      case change do
        :drop ->
          done

        {:new, inner} ->
          [done, encode_varint(key), encode_varint(IO.iodata_length(inner)) | inner]
      end

    {done, byte_size(orig) - byte_size(rest)}
  end

  defp finish(:same, _orig), do: :same
  defp finish({done, from}, orig), do: [done | binary_part(orig, from, byte_size(orig) - from)]

  defp encode_varint(n) when n < 0x80, do: <<n>>
  defp encode_varint(n), do: [<<1::1, n &&& 0x7F::7>> | encode_varint(n >>> 7)]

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
  defp field({:scalar, wire}, wire, _inner, _depth, counts, _lim), do: {:ok, counts, :same}
  defp field({:enum, known}, 0, inner, _depth, counts, lim), do: enum(known, inner, counts, lim)
  defp field(:string, 2, inner, _depth, counts, lim), do: utf8(inner, counts, lim)

  defp field({:leaf, :string}, 2, inner, _depth, counts, lim) do
    with {:ok, counts, :same} <- utf8(inner, counts, lim),
         do: same(count(:leaf, counts, lim))
  end

  # A repeated scalar: one element, or as many as a packed run holds (the
  # decoder builds a list cell for each).
  defp field({:leaf, {:enum, known}}, wire, inner, depth, counts, lim) when wire in [0, 2] do
    with {:ok, counts, :same} <- enum(known, inner, counts, lim),
         do: field({:leaf, :varint}, wire, inner, depth, counts, lim)
  end

  defp field({:leaf, packing}, 2, inner, _depth, counts, lim) when packing in [4, 8, :varint] do
    if whole?(packing, inner),
      do: same(count(:leaf, packed(packing, inner), counts, lim)),
      else: {:local, "#{lim.label} has a packed field that ends inside a value"}
  end

  defp field({:leaf, packing}, wire, _inner, _depth, counts, lim) do
    if wire == leaf_wire(packing),
      do: same(count(:leaf, counts, lim)),
      else: wrong_wire(lim)
  end

  # An unknown field: one element, not walked.
  defp field(:unknown, _wire, _inner, _depth, counts, lim), do: same(count(:unknown, counts, lim))

  # A known field sent with a wire type its type can't have: the decoder
  # refuses the whole message.
  defp field(child, wire, _inner, _depth, _counts, lim) when not is_atom(child) or wire != 2,
    do: wrong_wire(lim)

  defp field(child, 2, inner, depth, counts, lim) do
    if MapSet.member?(lim.skip, child),
      do: skippable(child, inner, depth, counts, lim),
      else: message(child, inner, depth, counts, lim)
  end

  defp wrong_wire(lim), do: {:local, "#{lim.label} has a field of the wrong wire type"}

  # Enum values (one, or a packed run, as varints) the decoder takes: none
  # negative as an int32 unless the enum has that number. A run that ends
  # inside a value is left to the packed check.
  defp enum(_known, <<>>, counts, _lim), do: {:ok, counts, :same}

  defp enum(known, inner, counts, lim) do
    with {value, rest} <- varint(inner),
         number = int32(value),
         true <- number >= 0 or MapSet.member?(known, number) do
      enum(known, rest, counts, lim)
    else
      :error -> {:ok, counts, :same}
      false -> {:local, "#{lim.label} has a negative enum value"}
    end
  end

  defp int32(value) do
    <<number::signed-32>> = <<value::32>>
    number
  end

  # The wire type of one value of a repeated scalar, sent unpacked.
  defp leaf_wire({:enum, _known}), do: 0
  defp leaf_wire(8), do: 1
  defp leaf_wire(4), do: 5
  defp leaf_wire(:varint), do: 0
  defp leaf_wire(_string_or_bytes), do: 2

  # A packed run holds whole values only.
  defp whole?(:varint, <<>>), do: true

  defp whole?(:varint, inner) do
    case varint(inner) do
      {_value, rest} -> whole?(:varint, rest)
      :error -> false
    end
  end

  defp whole?(width, inner), do: rem(byte_size(inner), width) == 0

  defp utf8(inner, counts, lim) do
    if lim.utf8 and not String.valid?(inner),
      do: {:local, "#{lim.label} has a string that isn't UTF-8"},
      else: {:ok, counts, :same}
  end

  defp changed({:ok, counts, :same}), do: {:ok, counts, :same}
  defp changed({:ok, counts, out}), do: {:ok, counts, {:new, out}}
  defp changed(other), do: other

  defp same({:ok, counts}), do: {:ok, counts, :same}
  defp same(other), do: other

  defp message(child, inner, depth, counts, lim) do
    with {:ok, counts} <- count(child, counts, lim) do
      if depth + 1 > lim.depth,
        do: {:local, "#{lim.label} nested deeper than #{lim.depth}"},
        else: changed(walk(inner, child, depth + 1, counts, lim))
    end
  end

  # A message that is left out, rather than refusing the whole, when it
  # nests too deep or holds too many elements of its own: what it would
  # have counted is taken back.
  defp skippable(child, inner, depth, {items, elements, local, skipped, group, needs}, lim) do
    case message(child, inner, depth, {items, elements, 0, skipped, group, needs}, lim) do
      {:ok, {items, elements, _own, skipped, group, needs}, change} ->
        {:ok, {items, elements, local && local + 1, skipped, group, needs}, change}

      {:local, _why} ->
        {:ok, {items, elements, local, skipped + 1, group, needs}, :drop}

      other ->
        other
    end
  end

  # The values in a packed run (whole, see whole?/2).
  defp packed(:varint, inner), do: byte_size(inner) - count_continued(inner, 0)
  defp packed(width, inner), do: div(byte_size(inner), width)

  # Bytes with the continuation bit set: every byte but the last of a varint.
  defp count_continued(<<1::1, _::7, rest::binary>>, n), do: count_continued(rest, n + 1)
  defp count_continued(<<0::1, _::7, rest::binary>>, n), do: count_continued(rest, n)
  defp count_continued(<<>>, n), do: n

  defp count(child, counts, lim), do: count(child, 1, counts, lim)

  defp count(child, n, {items, elements, local, skipped, group, needs}, lim) do
    item = if child in lim.item_types, do: 1, else: 0
    items = items + item
    elements = elements + n
    local = local && local + n
    group = group && {elem(group, 0) + item, elem(group, 1) + n}

    # A record past its own bound goes first: what it counted is taken back,
    # so it can't make the totals refuse the whole.
    cond do
      local && local > lim.item_elements ->
        {:local, "#{lim.label} has a record of more than #{lim.item_elements} elements"}

      items > lim.items ->
        total(lim, "#{lim.label} has more than #{lim.items} items")

      elements > lim.elements ->
        total(lim, "#{lim.label} has more than #{lim.elements} elements")

      true ->
        share(group, lim, {:ok, {items, elements, local, skipped, group, needs}})
    end
  end

  # With shares, a total passed (which they keep from happening) is a fault
  # of the innermost skippable message, like a share passed. The measuring
  # walk has no totals.
  defp total(%{share: {_, _}}, why), do: {:local, why}
  defp total(_lim, why), do: {:error, why}

  # A top-level field past its share: a fault of the innermost skippable
  # message, named after the total it shares.
  defp share({items, _}, %{share: {max, _}} = lim, _ok) when items > max,
    do: {:local, "#{lim.label} has more than #{lim.items} items"}

  defp share({_, elements}, %{share: {_, max}} = lim, _ok) when elements > max,
    do: {:local, "#{lim.label} has more than #{lim.elements} elements"}

  defp share(_group, _lim, ok), do: ok

  # A varint's bytes are its field's (an enum value is read from them).
  defp skip(0, bin) do
    with {_, rest} <- varint(bin),
         do: {:ok, binary_part(bin, 0, byte_size(bin) - byte_size(rest)), rest}
  end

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
