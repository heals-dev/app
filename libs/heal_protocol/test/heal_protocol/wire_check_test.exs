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

  test "known scalars don't count; unknown fields do" do
    patient = <<0x0A, 1, ?p>>
    hello = ld(1, :binary.copy(patient, 50))
    assert :ok = WireCheck.check(V1.ProbeMessage, hello, max_elements: 1)

    unknown = <<9 <<< 3 ||| 0, 1>> <> <<10 <<< 3 ||| 1, 0::64>> <> <<11 <<< 3 ||| 5, 0::32>>
    assert :ok = WireCheck.check(V1.ProbeMessage, unknown, max_elements: 3)

    assert {:error, "message has more than 2 elements"} =
             WireCheck.check(V1.ProbeMessage, unknown, max_elements: 2)

    # A message field sent as a varint isn't merged: one element, not walked.
    as_varint = <<1 <<< 3 ||| 0, 1>>
    assert :ok = WireCheck.check(V1.ProbeMessage, as_varint <> as_varint, max_elements: 2)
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

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<1::1, n &&& 127::7>> <> varint(n >>> 7)
end
