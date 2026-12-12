defmodule HealProtocol.WireCheckTest.Signed do
  @moduledoc false
  use Protobuf, enum: true, syntax: :proto3

  field(:SIGNED_ZERO, 0)
  field(:SIGNED_MINUS_ONE, -1)
end

defmodule HealProtocol.WireCheckTest.Enums do
  @moduledoc false
  use Protobuf, syntax: :proto3

  field(:one, 1, type: Heals.V1.Severity, enum: true)
  field(:many, 2, repeated: true, type: Heals.V1.Severity, enum: true, packed: true)
  field(:signed, 3, type: HealProtocol.WireCheckTest.Signed, enum: true)
end

defmodule HealProtocol.WireCheckTest.EnumBatch do
  @moduledoc false
  use Protobuf, syntax: :proto3

  field(:records, 1, repeated: true, type: HealProtocol.WireCheckTest.Enums)
end

defmodule HealProtocol.WireCheckTest do
  use ExUnit.Case, async: true

  alias Google.Protobuf.{ListValue, Struct, Value}
  alias HealProtocol.{ProtoCodec, WireCheck}
  alias Heals.V1

  import Bitwise

  # A length-delimited field.
  defp ld(num, bin), do: <<num <<< 3 ||| 2>> <> varint(byte_size(bin)) <> bin

  defp probe(body), do: V1.ProbeMessage.encode(%V1.ProbeMessage{body: body})

  test "a well-formed message passes" do
    hello = %V1.Hello{patient: "p", vitals: ["a", "b"], queries: ["q"], probe_nonce: "n"}
    assert :ok = WireCheck.check(V1.ProbeMessage, probe({:hello, hello}))

    signals = %V1.SignalBatch{
      signals: [%V1.Signal{id: "1", data: HealProtocol.JSON.to_struct(%{"k" => [1, 2]})}],
      dropped: 3
    }

    assert :ok = WireCheck.check(V1.ProbeMessage, probe({:signals, signals}))

    # A map field's entries repeat its field number: they are not merged.
    result = HealProtocol.JSON.to_struct(%{"a" => %{"b" => 1, "c" => 2}, "d" => [1, %{"e" => 2}]})
    query_result = %V1.QueryResult{query_id: "q", ok: true, result: result}
    assert :ok = WireCheck.check(V1.ProbeMessage, probe({:query_result, query_result}))
    assert :ok = WireCheck.check(V1.ProbeMessage, <<>>)
  end

  test "a singular message field repeated in one message is refused" do
    hello = ld(1, <<>>)

    assert {:error, "message repeats a singular field (1) in a message"} =
             WireCheck.check(V1.ProbeMessage, hello <> hello)

    # Another oneof member in between doesn't reset it.
    assert {:error, "message repeats a singular field (1)" <> _} =
             WireCheck.check(V1.ProbeMessage, hello <> ld(2, <<>>) <> hello)

    # Nested: Value.list_value inside a query's args.
    list = ld(6, ld(1, <<>>))
    value = list <> list
    entry = ld(1, "k") <> ld(2, value)
    query = ld(3, ld(1, entry))

    assert {:error, "message repeats a singular field (6)" <> _} =
             WireCheck.check(V1.HealerMessage, ld(3, query))

    # The same fields, each once per message, are fine.
    assert :ok = WireCheck.check(V1.HealerMessage, ld(3, ld(3, ld(1, ld(1, "k") <> ld(2, list)))))
  end

  # The decoder merges every repeat into the one before with `++`: thousands
  # of one-element lists cost it quadratic time. The check refuses at once.
  test "the quadratic merge never reaches the decoder" do
    one = ld(6, ld(1, <<0x1A, 0>>))
    bin = ld(1, ld(1, "k") <> ld(2, :binary.copy(one, 20_000)))

    {us, result} = :timer.tc(fn -> WireCheck.check(Struct, bin) end)
    assert {:error, "message repeats a singular field (6)" <> _} = result
    assert us < 1_000_000
  end

  test "repeated message fields and repeated scalars count as elements" do
    hello = %V1.Hello{vitals: ["a", "b", "c"], remedies: [%V1.RemedyDescriptor{}]}
    bin = probe({:hello, hello})
    # hello, 3 vitals, 1 remedy.
    assert :ok = WireCheck.check(V1.ProbeMessage, bin, max_elements: 5)
    assert {:ok, %{elements: 5, items: 0}} = WireCheck.measure(V1.ProbeMessage, bin)

    assert {:error, "message has more than 4 elements"} =
             WireCheck.check(V1.ProbeMessage, bin, max_elements: 4)
  end

  defmodule Packed do
    @moduledoc false
    use Protobuf, syntax: :proto3

    field(:counts, 1, repeated: true, type: :uint64)
    field(:sums, 2, repeated: true, type: :double)
    field(:small, 3, repeated: true, type: :fixed32)
    field(:names, 4, repeated: true, type: :string)
    field(:blobs, 5, repeated: true, type: :bytes)
  end

  test "a packed run counts each value in it" do
    msg = %Packed{counts: [1, 300, 2], sums: [1.0, 2.0], small: [7, 8, 9, 10], names: ["a"]}
    bin = Packed.encode(msg)
    assert {:ok, %{elements: 10}} = WireCheck.measure(Packed, bin)

    assert {:error, "message has more than 9 elements"} =
             WireCheck.check(Packed, bin, max_elements: 9)

    # A few KB that would decode to a million list cells.
    run = ld(1, :binary.copy(<<1>>, 1_000_000))
    assert {:error, "message has more than 100000 elements"} = WireCheck.check(Packed, run)
    assert {:ok, %{elements: 1_000_000}} = WireCheck.measure(Packed, run, max_elements: 2_000_000)
    # A run that ends inside a value: the decoder refuses it, and so does the check.
    partial = ld(2, <<0::64, 0::64, 0::64, 0::8>>)
    assert_raise FunctionClauseError, fn -> Packed.decode(partial) end

    assert {:error, "message has a packed field that ends inside a value"} =
             WireCheck.check(Packed, partial)

    assert {:error, "message has a packed field" <> _} = WireCheck.check(Packed, ld(1, <<0x80>>))
    # Strings aren't packed: each occurrence is one element.
    assert {:ok, %{elements: 1}} = WireCheck.measure(Packed, ld(4, "abcdefgh"))
  end

  test "repeated scalars sent unpacked count one each; another wire type is refused" do
    unpacked =
      <<1 <<< 3 ||| 0, 5>> <> <<2 <<< 3 ||| 1, 0::64>> <> <<3 <<< 3 ||| 5, 0::32>> <> ld(5, "ab")

    assert %Packed{counts: [5], sums: [+0.0], small: [0], blobs: ["ab"]} = Packed.decode(unpacked)
    assert {:ok, %{elements: 4}} = WireCheck.measure(Packed, unpacked)

    # A double sent as a 32-bit value, and bytes sent as a varint.
    for bad <- [<<2 <<< 3 ||| 5, 0::32>>, <<5 <<< 3 ||| 0, 1>>] do
      assert {:error, "message has a field of the wrong wire type"} = WireCheck.check(Packed, bad)
    end
  end

  test "known scalars don't count; unknown fields do" do
    patient = <<0x0A, 1, ?p>>
    hello = ld(1, :binary.copy(patient, 50))
    assert :ok = WireCheck.check(V1.ProbeMessage, hello, max_elements: 1)

    unknown = <<9 <<< 3 ||| 0, 1>> <> <<10 <<< 3 ||| 1, 0::64>> <> <<11 <<< 3 ||| 5, 0::32>>
    assert :ok = WireCheck.check(V1.ProbeMessage, unknown, max_elements: 3)

    assert {:error, "message has more than 2 elements"} =
             WireCheck.check(V1.ProbeMessage, unknown, max_elements: 2)

    # A message field sent as a varint: the decoder refuses it, and so does the check.
    as_varint = <<1 <<< 3 ||| 0, 1>>
    assert_raise Protobuf.DecodeError, fn -> V1.ProbeMessage.decode(as_varint) end

    assert {:error, "message has a field of the wrong wire type"} =
             WireCheck.check(V1.ProbeMessage, as_varint)
  end

  test "depth" do
    nested =
      Enum.reduce(1..5, %Value{kind: {:null_value, :NULL_VALUE}}, fn _, v ->
        %Value{kind: {:list_value, %ListValue{values: [v]}}}
      end)

    bin = Value.encode(nested)
    assert :ok = WireCheck.check(Value, bin, max_depth: 10)

    assert {:error, "v nested deeper than 3"} =
             WireCheck.check(Value, bin, max_depth: 3, label: "v")
  end

  test "items" do
    batch = %V1.SignalBatch{signals: [%V1.Signal{}, %V1.Signal{}, %V1.Signal{}]}
    bin = probe({:signals, batch})
    assert :ok = WireCheck.check(V1.ProbeMessage, bin, items: {[V1.Signal], 3})

    assert {:error, "message has more than 2 items"} =
             WireCheck.check(V1.ProbeMessage, bin, items: {[V1.Signal], 2})
  end

  describe "skipping" do
    defp deep(levels) do
      value =
        Enum.reduce(1..levels, %Value{kind: {:null_value, :NULL_VALUE}}, fn _, v ->
          %Value{kind: {:list_value, %ListValue{values: [v]}}}
        end)

      %Struct{fields: %{"x" => value}}
    end

    defp wide(n),
      do: %Struct{fields: Map.new(1..n, &{"k#{&1}", %Value{kind: {:bool_value, true}}})}

    defp batch(signals), do: probe({:signals, %V1.SignalBatch{batch_id: 7, signals: signals}})

    test "a record too deep or too large is left out and counted; the rest is kept" do
      ok = %V1.Signal{id: "ok", patient: "a", data: wide(2)}
      too_deep = %V1.Signal{id: "deep", patient: "b", data: deep(20)}
      too_wide = %V1.Signal{id: "wide", patient: "c", data: wide(50)}
      bin = batch([ok, too_deep, ok, too_wide])
      opts = [skip: [V1.Signal], max_depth: 12, max_item_elements: 30, items: {[V1.Signal], 3}]

      # Without skipping, one record refuses the whole.
      assert {:error, "message nested deeper than 12"} =
               WireCheck.check(V1.ProbeMessage, bin, Keyword.delete(opts, :skip))

      assert {:ok, %{skipped: 2, items: 2, bin: kept}} =
               WireCheck.measure(V1.ProbeMessage, bin, opts)

      assert %V1.ProbeMessage{body: {:signals, %V1.SignalBatch{batch_id: 7, signals: signals}}} =
               V1.ProbeMessage.decode(kept)

      assert Enum.map(signals, & &1.id) == ["ok", "ok"]
      assert kept == batch([ok, ok])

      # What was left out counts toward no total.
      {:ok, %{elements: kept_elements}} = WireCheck.measure(V1.ProbeMessage, kept)
      assert {:ok, %{elements: ^kept_elements}} = WireCheck.measure(V1.ProbeMessage, bin, opts)

      # Nothing left out: the same binary back; totals still refuse the whole.
      fine = batch([ok])
      assert {:ok, %{skipped: 0, bin: ^fine}} = WireCheck.measure(V1.ProbeMessage, fine, opts)

      assert {:error, "message has more than 3 items"} =
               WireCheck.check(V1.ProbeMessage, batch([ok, ok, ok, ok]), opts)

      assert {:error, "message repeats a singular field" <> _} =
               WireCheck.check(V1.ProbeMessage, ld(2, <<>>) <> ld(2, <<>>), opts)
    end

    test "a long rewritten message keeps a correct length" do
      big = %V1.Signal{id: String.duplicate("x", 300), patient: "a"}
      bin = batch([big, %V1.Signal{id: "deep", data: deep(20)}])

      assert {:ok, %{skipped: 1, bin: kept}} =
               WireCheck.measure(V1.ProbeMessage, bin, skip: [V1.Signal], max_depth: 12)

      assert kept == batch([big])
    end

    test "with shares, the totals cut the largest top-level fields, not the whole" do
      small = fn id -> V1.Signal.encode(%V1.Signal{id: id, data: wide(2)}) end
      big = V1.Signal.encode(%V1.Signal{id: "big", data: wide(40)})
      bin = ld(1, small.("a")) <> ld(1, big) <> ld(1, small.("b")) <> ld(1, small.("c"))
      {:ok, %{elements: all}} = WireCheck.measure(V1.SignalBatch, bin)
      {:ok, %{elements: one_small}} = WireCheck.measure(V1.SignalBatch, ld(1, small.("a")))
      max = all - 10
      opts = [skip: [V1.Signal], max_elements: max]

      # Without shares, the total refuses every signal.
      assert {:error, "message has more than " <> _} =
               WireCheck.measure(V1.SignalBatch, bin, opts)

      # With them, only the big one gives up what is past its share.
      assert {:ok, %{skipped: 1, elements: kept, bin: out}} =
               WireCheck.measure(V1.SignalBatch, bin, [share: true] ++ opts)

      assert kept == 3 * one_small
      ids = Enum.map(V1.SignalBatch.decode(out).signals, & &1.id)
      assert ids == ["a", "b", "c"]

      # Within the totals, shares change nothing.
      assert {:ok, %{skipped: 0, bin: ^bin}} =
               WireCheck.measure(V1.SignalBatch, bin, share: true, skip: [V1.Signal])

      # Items too: the share is a whole number of them, so four signals of
      # one item each in a total of three get none.
      items = [skip: [V1.Signal], items: {[V1.Signal], 3}, share: true]
      assert {:ok, %{items: 0, skipped: 4}} = WireCheck.measure(V1.SignalBatch, bin, items)
    end

    test "a field the decoder refuses leaves out its record only" do
      ok = V1.Signal.encode(%V1.Signal{id: "ok", data: wide(1)})
      opts = [skip: [V1.Signal]]

      bad = [
        # A string, an enum and a message field, each with a wire type of another type.
        <<1 <<< 3 ||| 0, 1>>,
        <<8 <<< 3 ||| 1, 0::64>>,
        <<6 <<< 3 ||| 0, 1>>,
        # Field number 0, one past 2^29 - 1, and a tag padded to 6 bytes.
        <<0, 1>>,
        varint(1 <<< 32) <> <<1>>,
        <<0xA0, 0x81, 0x80, 0x80, 0x80, 0x00, 1>>
      ]

      for field <- bad do
        bin = ld(1, ok) <> ld(1, ld(2, "x") <> field) <> ld(1, ok)
        assert_raise Protobuf.DecodeError, fn -> V1.SignalBatch.decode(bin) end
        assert {:error, _} = WireCheck.check(V1.SignalBatch, bin)

        assert {:ok, %{skipped: 1, bin: out}} = WireCheck.measure(V1.SignalBatch, bin, opts),
               inspect(field)

        assert out == ld(1, ok) <> ld(1, ok)
        assert length(V1.SignalBatch.decode(out).signals) == 2
      end
    end

    test "a negative enum value leaves out its record only, single, unpacked or packed" do
      alias HealProtocol.WireCheckTest.{EnumBatch, Enums}

      ok = Enums.encode(%Enums{one: :SEVERITY_ERROR, many: [:SEVERITY_INFO, 7]})
      opts = [skip: [Enums]]
      minus_one = varint((1 <<< 64) - 1)

      bad = [
        # Single; a value negative only as an int32 (its low 32 bits).
        <<1 <<< 3 ||| 0>> <> minus_one,
        <<1 <<< 3 ||| 0>> <> varint(0x80000000),
        # Repeated, unpacked and in a packed run.
        <<2 <<< 3 ||| 0>> <> minus_one,
        ld(2, <<1>> <> minus_one <> <<2>>)
      ]

      for field <- bad do
        bin = ld(1, ok) <> ld(1, field) <> ld(1, ok)
        assert_raise FunctionClauseError, fn -> EnumBatch.decode(bin) end
        assert {:error, "message has a negative enum value"} = WireCheck.check(EnumBatch, bin)

        assert {:ok, %{skipped: 1, bin: out}} = WireCheck.measure(EnumBatch, bin, opts),
               inspect(field)

        assert out == ld(1, ok) <> ld(1, ok)
        assert length(EnumBatch.decode(out).records) == 2
      end

      # The enum's own negative numbers, and unknown positive ones, decode.
      fine = ld(1, <<3 <<< 3 ||| 0>> <> minus_one <> <<1 <<< 3 ||| 0, 99>>)
      assert {:ok, %{skipped: 0, bin: ^fine}} = WireCheck.measure(EnumBatch, fine, opts)
      assert [%{signed: :SIGNED_MINUS_ONE, one: 99}] = EnumBatch.decode(fine).records
    end

    test "with shares, bytes that aren't protobuf are refused, and an empty field shares nothing" do
      opts = [skip: [V1.Signal], share: true, max_elements: 10]
      assert :error = WireCheck.measure(V1.SignalBatch, <<0xFF>>, opts)

      signal = ld(1, V1.Signal.encode(%V1.Signal{id: "a", data: wide(4)}))
      bin = <<0x10, 1>> <> ld(1, "") <> signal <> signal
      assert {:ok, %{skipped: skipped}} = WireCheck.measure(V1.SignalBatch, bin, opts)
      assert skipped >= 1
    end

    test "with groups, many fields of one group share its part only" do
      small = fn id, patient -> ld(1, V1.Signal.encode(%V1.Signal{id: id, patient: patient})) end
      flood = Enum.map_join(1..50, &small.("f#{&1}", "flood"))
      bin = flood <> small.("v", "victim")
      opts = [skip: [V1.Signal], items: {[V1.Signal], 20}, share: true]

      # Each field its own group: 51 fields in a total of 20 get none.
      assert {:ok, %{items: 0, skipped: 51}} = WireCheck.measure(V1.SignalBatch, bin, opts)

      # By patient: the victim keeps its one; the flood shares the other 19.
      group = fn signal -> V1.Signal.decode(signal).patient end

      assert {:ok, %{items: 1, skipped: 50, bin: out}} =
               WireCheck.measure(V1.SignalBatch, bin, [group: group] ++ opts)

      assert [%{id: "v"}] = V1.SignalBatch.decode(out).signals
    end

    test "with shares, one group far past the totals is levelled, not a refusal of the others" do
      small = fn id, patient -> ld(1, V1.Signal.encode(%V1.Signal{id: id, patient: patient})) end
      victim = small.("v", "victim")
      group = fn signal -> V1.Signal.decode(signal).patient end
      opts = [skip: [V1.Signal], items: {[V1.Signal], 20}, share: true, group: group]

      # The flood holds ten times the item total, before and after the victim.
      flood = Enum.map_join(1..100, &small.("f#{&1}", "flood"))
      bin = flood <> victim <> flood

      assert {:ok, %{items: 1, skipped: 200, bin: out}} =
               WireCheck.measure(V1.SignalBatch, bin, opts)

      assert [%{id: "v"}] = V1.SignalBatch.decode(out).signals

      # And ten times the element total.
      wide = ld(1, V1.Signal.encode(%V1.Signal{id: "w", patient: "flood", data: wide(30)}))
      bin = :binary.copy(wide, 20) <> victim
      opts = [skip: [V1.Signal], max_elements: 60, share: true, group: group]

      assert {:ok, %{skipped: 20, bin: out}} = WireCheck.measure(V1.SignalBatch, bin, opts)
      assert [%{id: "v"}] = V1.SignalBatch.decode(out).signals
    end

    test "with shares, millions of empty top-level fields are levelled within a small heap" do
      # About 2M empty signals in 4 MB (a few KB gzipped): past the totals
      # many times over, measured in one walk without keeping a count for
      # each, then each given its share (none: they are more than the totals).
      bin = :binary.copy(ld(1, ""), 2_000_000)
      otlp_like = [items: {[V1.Signal], 10_000}, group: fn _ -> nil end]

      for opts <- [otlp_like, [group: fn _ -> nil end], []] do
        {pid, ref} =
          spawn_monitor(fn ->
            Process.flag(:max_heap_size, %{
              size: div(8 * 1024 * 1024, :erlang.system_info(:wordsize)),
              kill: true,
              error_logger: false
            })

            exit(
              {:done,
               WireCheck.measure(V1.SignalBatch, bin, [skip: [V1.Signal], share: true] ++ opts)}
            )
          end)

        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 60_000
        assert {:done, {:ok, %{skipped: 2_000_000, bin: ""}}} = reason, inspect(opts)
      end
    end

    test "with shares, groups past a total are noted as one, within a small heap" do
      # 300,000 signals, each a group of its own, in a total of 1,000 items:
      # the first 1,000 groups are noted on their own, the rest as one, and
      # none gets a share (each holds an item).
      bin = Enum.map_join(1..300_000, &ld(1, ld(2, Integer.to_string(&1, 36))))
      opts = [skip: [V1.Signal], share: true, items: {[V1.Signal], 1_000}, group: & &1]

      {pid, ref} =
        spawn_monitor(fn ->
          Process.flag(:max_heap_size, %{
            size: div(16 * 1024 * 1024, :erlang.system_info(:wordsize)),
            kill: true,
            error_logger: false
          })

          exit({:done, WireCheck.measure(V1.SignalBatch, bin, opts)})
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 60_000
      assert {:done, {:ok, %{items: 0, skipped: 300_000, bin: ""}}} = reason
    end

    test "delimited/3 folds over length-delimited fields only" do
      bin = ld(1, "a") <> <<2 <<< 3 ||| 0, 5>> <> ld(3, "b")
      assert [{3, "b"}, {1, "a"}] = WireCheck.delimited(bin, [], &[{&1, &2} | &3])
      assert :error = WireCheck.delimited(<<0x0A, 5, 1>>, [], &[{&1, &2} | &3])
    end

    test "with utf8, a string that isn't UTF-8 leaves out its record only" do
      ok = V1.Signal.encode(%V1.Signal{id: "ok", data: wide(1)})
      bad_id = ld(1, <<0xFF, 0xFE>>)
      bad_key = ld(6, ld(1, ld(1, <<0xC3>>) <> ld(2, <<>>)))
      opts = [skip: [V1.Signal], utf8: true]

      for bad <- [bad_id, bad_key] do
        bin = ld(1, ok) <> ld(1, bad) <> ld(1, ok)
        assert_raise Protobuf.DecodeError, fn -> V1.SignalBatch.decode(bin) end
        assert {:ok, %{skipped: 0}} = WireCheck.measure(V1.SignalBatch, bin, skip: [V1.Signal])

        assert {:ok, %{skipped: 1, bin: out}} = WireCheck.measure(V1.SignalBatch, bin, opts)
        assert out == ld(1, ok) <> ld(1, ok)
        assert length(V1.SignalBatch.decode(out).signals) == 2
      end

      # A repeated string, and outside anything skippable: refused.
      hello = ld(6, "vital") <> ld(6, <<0xFF>>)

      assert {:error, "message has a string that isn't UTF-8"} =
               WireCheck.measure(V1.Hello, hello, utf8: true)

      assert :ok = WireCheck.check(V1.Hello, hello)
    end

    test "after a record is left out, the fields kept cost no heap of their own" do
      # A dropped record, then 300,000 known scalars (which count toward no
      # bound): kept as one slice, not one each.
      n = 300_000
      deep = ld(1, V1.Signal.encode(%V1.Signal{id: "deep", data: deep(20)}))
      scalars = :binary.copy(<<2 <<< 3 ||| 0, 1>>, n)
      bin = ld(2, deep <> scalars)
      opts = [skip: [V1.Signal], max_depth: 12]

      {pid, ref} =
        spawn_monitor(fn ->
          Process.flag(:max_heap_size, %{
            size: div(2 * 1024 * 1024, :erlang.system_info(:wordsize)),
            kill: true,
            error_logger: false
          })

          {:ok, %{skipped: 1, bin: kept}} = WireCheck.measure(V1.ProbeMessage, bin, opts)
          exit({:kept, kept})
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, {:kept, kept}}, 30_000
      assert kept == ld(2, scalars)
    end
  end

  test "bytes that aren't protobuf" do
    # Truncated length, truncated fixed fields, a group, a varint too long.
    for bad <- [
          <<0x0A, 5, 1>>,
          <<1 <<< 3 ||| 1, 0>>,
          <<1 <<< 3 ||| 5, 0>>,
          <<1 <<< 3 ||| 3>>,
          <<0x80>>,
          <<0x08>> <> :binary.copy(<<0xFF>>, 10) <> <<1>>
        ] do
      assert :error = WireCheck.check(V1.ProbeMessage, bad), inspect(bad)
    end
  end

  describe "ProtoCodec" do
    test "decodes and encodes like GRPC.Codec.Proto" do
      assert ProtoCodec.name() == "proto"
      msg = %V1.ProbeMessage{body: {:hello, %V1.Hello{patient: "p"}}}
      bin = msg |> ProtoCodec.encode() |> IO.iodata_to_binary()
      assert ProtoCodec.decode(bin, V1.ProbeMessage) == msg
    end

    test "refuses before decoding" do
      hello = ld(1, <<>>)

      assert_raise GRPC.RPCError, ~r/Heals.V1.ProbeMessage repeats a singular field/, fn ->
        ProtoCodec.decode(hello <> hello, V1.ProbeMessage)
      end

      assert_raise GRPC.RPCError, ~r/invalid protobuf/, fn ->
        ProtoCodec.decode(<<0x0A, 5>>, V1.HealerMessage)
      end
    end

    test "bounds by message type" do
      many = :binary.copy(<<15 <<< 3 ||| 0, 0>>, 100_001)
      assert :ok = ProtoCodec.check(many, V1.ProbeMessage)
      assert {:ok, %{elements: 100_001}} = ProtoCodec.measure(many, V1.ProbeMessage)

      assert {:error, "Heals.V1.HealerMessage has more than 100000 elements"} =
               ProtoCodec.check(many, V1.HealerMessage)
    end
  end

  describe "the ProbeMessage budget" do
    @budget 262_144
    # What one message at the budget may cost to decode (ProtoCodec's moduledoc).
    @max_heap_bytes 64 * 1024 * 1024

    # The shapes that cost the most heap per element, each exactly at the budget.
    defp worst_shapes do
      n = @budget
      empty = fn count, tag -> :binary.copy(<<tag <<< 3 ||| 2, 0>>, count) end
      batch = fn signals -> ld(2, signals) end
      in_signal = fn inner -> batch.(ld(1, inner)) end
      data = fn struct -> in_signal.(ld(6, struct)) end

      entries =
        for i <- 1..div(n - 3, 2), into: <<>> do
          key = Integer.to_string(i, 36)
          ld(1, ld(1, key) <> ld(2, <<>>))
        end

      %{
        # n empty Signals: an 11-field struct each.
        empty_signals: batch.(empty.(n - 1, 1)),
        # Unknown fields, kept one by one.
        unknown_fields: in_signal.(:binary.copy(<<15 <<< 3 ||| 0, 0>>, n - 2)),
        # Empty strings in a repeated field.
        vitals: ld(1, empty.(n - 1, 6)),
        # Empty Values in a ListValue in a signal's data.
        list_values: data.(ld(1, ld(1, "a") <> ld(2, ld(6, empty.(n - 6, 1))))),
        # Struct entries, each its own key and an empty Value.
        struct_entries: data.(entries),
        # Empty remedy descriptors in a Hello.
        remedies: ld(1, empty.(n - 1, 5))
      }
    end

    test "is what a probe message may hold" do
      assert ProtoCodec.max_elements(V1.ProbeMessage) == @budget
      over = ld(1, :binary.copy(<<6 <<< 3 ||| 2, 0>>, @budget))

      assert {:ok, %{elements: @budget}} =
               ProtoCodec.measure(ld(1, :binary.copy(<<50, 0>>, @budget - 1)), V1.ProbeMessage)

      assert {:error, "Heals.V1.ProbeMessage has more than 262144 elements"} =
               ProtoCodec.check(over, V1.ProbeMessage)

      # More than a probe sends: a full batch of signals with 64 data values each.
      data = HealProtocol.JSON.to_struct(Map.new(1..64, &{"key-#{&1}", &1}))
      signal = %V1.Signal{id: "i", time: %Google.Protobuf.Timestamp{seconds: 1}, data: data}
      full = probe({:signals, %V1.SignalBatch{signals: List.duplicate(signal, 500)}})
      assert :ok = ProtoCodec.check(full, V1.ProbeMessage)
    end

    @tag timeout: 120_000
    test "decodes the worst message at the budget within #{div(@max_heap_bytes, 1024 * 1024)} MiB of heap" do
      over =
        for {shape, bin} <- worst_shapes(),
            reason = decode_within(bin, @max_heap_bytes),
            reason != :decoded,
            do: {shape, reason}

      assert over == [], "past the heap bound: #{inspect(over)}"
    end
  end

  # Decodes `bin` in a process that is killed past `bytes` of heap.
  defp decode_within(bin, bytes) do
    assert {:ok, %{elements: elements}} = ProtoCodec.measure(bin, V1.ProbeMessage)
    assert elements in (@budget - 2)..@budget
    assert byte_size(bin) <= 2 * 1024 * 1024

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{
          size: div(bytes, :erlang.system_info(:wordsize)),
          kill: true,
          error_logger: false
        })

        _ = ProtoCodec.decode(bin, V1.ProbeMessage)
        exit(:decoded)
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> reason
    after
      60_000 -> :timeout
    end
  end

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<1::1, n &&& 127::7>> <> varint(n >>> 7)
end
