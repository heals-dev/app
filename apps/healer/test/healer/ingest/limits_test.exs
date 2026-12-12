defmodule Healer.Ingest.LimitsTest do
  @moduledoc "The decode bounds on ingest bodies, and the failed-token throttle."
  use ExUnit.Case, async: false

  alias Healer.Ingest.{Limits, Throttle}

  describe "JSON" do
    test "decodes within the bounds; errors name the bound" do
      assert Limits.decode!(~s({"a": [1, 2, {"b": "c"}]})) == %{"a" => [1, 2, %{"b" => "c"}]}
      assert {:ok, %{"a" => 1}} = Limits.decode_json(~s({"a": 1}))
      assert {:error, "invalid JSON"} = Limits.decode_json("{nope")

      assert {:error, "JSON nested deeper than 32"} =
               Limits.decode_json(String.duplicate("[", 40))

      assert_raise Plug.BadRequestError, fn -> Limits.decode!(String.duplicate("{", 40)) end
    end

    test "strings and escapes don't count as structure" do
      # Depth 1 holds although the strings are full of brackets.
      assert :ok = Limits.check_json(~s(["]]]]", "\\"[[[[\\"", "a,b,c"]), 1, 10)
      assert {:error, "JSON has more than 3 values"} = Limits.check_json("[1,2,3,4,5]", 5, 3)
      # An unterminated string is left for the decoder to reject.
      assert :ok = Limits.check_json(~s(["abc), 2, 10)
    end

    test "number literals are bounded before Jason builds a bignum" do
      max = String.duplicate("9", 64)
      assert {:ok, %{"n" => n}} = Limits.decode_json(~s({"n": #{max}}))
      assert n == String.to_integer(max)
      assert {:ok, [-1.5e10, 0]} = Limits.decode_json("[-1.5e10, 0]")

      long = String.duplicate("9", 65)

      for body <- [
            long,
            ~s({"n": #{long}}),
            ~s([1, -#{long}]),
            ~s([1#{String.duplicate("0", 64)}e5])
          ] do
        assert {:error, "JSON number longer than 64 characters"} = Limits.decode_json(body)
      end

      assert_raise Plug.BadRequestError, fn -> Limits.decode!(String.duplicate("1", 100_000)) end
      # Digits in a string are not a number.
      assert :ok = Limits.check_json(~s(["#{String.duplicate("9", 1000)}"]))
    end
  end

  describe "OTLP wire counts" do
    import Bitwise

    # A length-delimited field (wire type 2).
    defp ld(field, inner), do: <<field <<< 3 ||| 2>> <> uvarint(byte_size(inner)) <> inner

    defp uvarint(n) when n < 128, do: <<n>>
    defp uvarint(n), do: <<1::1, n &&& 127::7>> <> uvarint(n >>> 7)

    test "counts resources, scopes and records; other fields are skipped" do
      # One resource holding one scope holding two records: 4 items.
      records = ld(2, "") <> ld(2, "")
      resource = ld(2, records)
      # A varint field, a fixed64 field and a fixed32 field alongside.
      other = <<3 <<< 3 ||| 0, 150, 1, 4 <<< 3 ||| 1, 0::64, 5 <<< 3 ||| 5, 0::32>>
      body = ld(1, resource) <> other

      assert {:ok, _, 0} = Limits.check_otlp(:logs, body, max_items: 4)

      # Past a total, the resource's last record is left out, not the whole.
      assert {:ok, kept, 1} = Limits.check_otlp(:logs, body, max_items: 3)
      assert kept == ld(1, ld(2, ld(2, ""))) <> other
    end

    test "malformed wire data is an error, never a crash" do
      assert :error = Limits.check_otlp(:logs, <<0x0A, 10, 1, 2>>)
      assert :error = Limits.check_otlp(:logs, <<3 <<< 3 ||| 3>>)

      assert :error =
               Limits.check_otlp(
                 :logs,
                 <<0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF>>
               )

      assert :error = Limits.check_otlp(:logs, <<4 <<< 3 ||| 1, 0::16>>)
      assert {:ok, _, 0} = Limits.check_otlp(:logs, <<>>)
    end

    # One log record holding the given fields.
    defp record(fields), do: ld(1, ld(2, ld(2, fields)))

    test "a packed run of numbers counts each number" do
      # resource_metrics > scope_metrics > metric > exponential_histogram >
      # data_points > positive > bucket_counts: 400,000 one-byte varints,
      # one packed field, about 400 bytes gzipped.
      counts = ld(2, :binary.copy(<<1>>, 400_000))
      body = ld(1, ld(2, ld(2, ld(10, ld(1, ld(8, counts))))))
      assert byte_size(:zlib.gzip(body)) < 2_000

      # Past a record's own bound (and the total): that data point goes.
      assert {:ok, _, 1} = Limits.check_otlp(:metrics, body)

      small = ld(1, ld(2, ld(2, ld(10, ld(1, ld(8, ld(2, <<1, 2, 3>>)))))))
      # Six messages and three numbers.
      assert {:ok, _, 0} = Limits.check_otlp(:metrics, small, max_elements: 9)
      assert {:ok, _, 1} = Limits.check_otlp(:metrics, small, max_elements: 8)
    end

    test "attributes count against the element budget, not only records" do
      # One record with 50 attributes, each a key and a string value.
      attr = ld(1, "k") <> ld(2, ld(1, "v"))
      body = record(String.duplicate(ld(6, attr), 50))

      # 3 items + 50 attributes + 50 values = 103 elements.
      assert {:ok, _, 0} = Limits.check_otlp(:logs, body, max_elements: 103)

      assert {:ok, kept, 1} = Limits.check_otlp(:logs, body, max_elements: 102)
      assert kept == ld(1, ld(2, ""))
    end

    test "nested array and kvlist values count and are bounded in depth" do
      # body = AnyValue whose array holds an AnyValue whose kvlist holds a
      # KeyValue whose value is an AnyValue: nested n times.
      nest = fn n ->
        Enum.reduce(1..n, ld(1, "x"), fn _, inner -> ld(5, ld(1, ld(6, ld(1, ld(2, inner))))) end)
      end

      # request > resource_logs > scope_logs > log_record > body (AnyValue): depth 4.
      shallow = record(ld(5, nest.(2)))
      assert {:ok, _, 0} = Limits.check_otlp(:logs, shallow)

      # Too deep: that record is left out, the rest kept.
      deep = record(ld(5, nest.(10)))
      assert {:ok, kept, 1} = Limits.check_otlp(:logs, deep)
      assert kept == ld(1, ld(2, ""))

      two = ld(1, ld(2, ld(2, ld(5, nest.(10))) <> ld(2, ld(5, nest.(2)))))
      assert {:ok, ^shallow, 1} = Limits.check_otlp(:logs, two)

      # In a resource's attributes: that resource goes, with its records.
      attr = ld(1, "k") <> ld(2, nest.(10))
      other = ld(1, ld(1, ld(1, attr)) <> ld(2, ld(2, ld(5, nest.(2)))))
      assert {:ok, ^shallow, 1} = Limits.check_otlp(:logs, other <> shallow)

      # The innermost resource, scope or record around the fault goes.
      assert {:ok, kept, 1} = Limits.check_otlp(:logs, shallow, max_depth: 1)
      assert kept == ld(1, "")

      # A record with too many elements of its own is left out too.
      wide = record(String.duplicate(ld(6, ld(1, "k")), 30))

      assert {:ok, _, 1} =
               Limits.check_otlp(:logs, wide <> shallow, max_record_elements: 20)

      assert {:ok, _, 1} =
               Limits.check_otlp(:logs, record(ld(5, nest.(5))), max_elements: 20, max_depth: 100)
    end

    test "fields the schema doesn't know count as elements, at any depth and wire type" do
      # Field 2 of the request, fields 4, 13, 14 and 15 of a record: unknown,
      # kept by the decoder.
      top = String.duplicate(<<2 <<< 3 ||| 0, 0>>, 40)
      unknown = <<13 <<< 3 ||| 0, 0, 14 <<< 3 ||| 5, 0::32, 15 <<< 3 ||| 1, 0::64>> <> ld(4, "x")
      # A known scalar (time_unix_nano) replaces the last one: not counted.
      known = String.duplicate(<<1 <<< 3 ||| 1, 0::64>>, 100)
      body = top <> record(String.duplicate(unknown, 10) <> known)

      # 40 + 3 items + 40 in the record = 83 elements.
      assert {:ok, _, 0} = Limits.check_otlp(:logs, body, max_elements: 83)

      # The record goes; the top-level unknown fields, smaller, all fit.
      assert {:ok, _, 1} = Limits.check_otlp(:logs, body, max_elements: 82)

      # A small gzip of unknown varints can't get past the default budget.
      flood = String.duplicate(<<2 <<< 3 ||| 0, 0>>, 100_001)

      assert {:error, "OTLP request has more than 100000 elements"} =
               Limits.check_otlp(:logs, flood)

      # In an attribute's value (field 9 of AnyValue): 3 items, the
      # attribute, its value, and that one.
      kv = ld(1, "k") <> ld(2, <<9 <<< 3 ||| 0, 1>>)
      assert {:ok, _, 0} = Limits.check_otlp(:logs, record(ld(6, kv)), max_elements: 6)
      assert {:ok, _, 1} = Limits.check_otlp(:logs, record(ld(6, kv)), max_elements: 5)

      # A message field (the value) sent as a varint, which the decoder
      # refuses: its record is left out.
      assert {:ok, _, 1} = Limits.check_otlp(:logs, record(ld(6, kv <> <<2 <<< 3 ||| 0, 1>>)))
    end

    test "span attributes, events and links count" do
      kv = ld(1, "k") <> ld(2, ld(1, "v"))
      event = ld(3, kv)
      link = ld(4, kv)
      span = ld(9, kv) <> ld(11, event) <> ld(13, link) <> ld(15, ld(2, "msg"))
      body = ld(1, ld(2, ld(2, span)))

      # 3 items; span: attribute (2), event (1 + 2), link (1 + 2), status (1).
      assert {:ok, _, 0} = Limits.check_otlp(:traces, body, max_elements: 12)

      assert {:ok, _, 1} = Limits.check_otlp(:traces, body, max_elements: 11)
    end

    test "a singular message field repeated in one message is refused" do
      # The decoder merges repeats of a non-repeated message field into one
      # another (concatenating the lists inside), quadratic in their number.
      # Repeated ResourceLogs.resource, each with one attribute: 2 elements
      # per repeat, well under the element budget.
      resources = String.duplicate(ld(1, ld(1, ld(1, "k"))), 1_000)
      body = ld(1, resources)

      assert {:error, "OTLP request repeats a singular field (1) in a message"} =
               Limits.check_otlp(:logs, body)

      # Once per message is fine, in sibling messages too.
      one = ld(1, ld(1, ld(1, ld(1, "k"))) <> ld(2, ""))
      assert {:ok, _, 0} = Limits.check_otlp(:logs, one <> one)

      # Deeper: a span's status, an attribute's value, a record's body.
      span = ld(15, ld(2, "a")) <> ld(15, ld(2, "b"))

      assert {:error, "OTLP request repeats a singular field (15)" <> _} =
               Limits.check_otlp(:traces, ld(1, ld(2, ld(2, span))))

      kv = ld(1, "k") <> ld(2, ld(1, "v")) <> ld(2, ld(1, "w"))
      assert {:error, _} = Limits.check_otlp(:logs, record(ld(6, kv)))
      assert {:error, _} = Limits.check_otlp(:logs, record(ld(5, "") <> ld(5, "")))

      # Repeated fields (attributes) and scalars may repeat.
      attrs = String.duplicate(ld(6, ld(1, "k")), 10) <> ld(3, "a") <> ld(3, "b")
      assert {:ok, _, 0} = Limits.check_otlp(:logs, record(attrs))
    end
  end

  describe "throttle" do
    setup do
      Throttle.reset()
      on_exit(&Throttle.reset/0)
    end

    test "ten failures in a minute block an address; others stay open" do
      peer = {10, 9, 9, 9}
      refute Throttle.blocked?(peer)
      for _ <- 1..9, do: Throttle.failed(peer)
      refute Throttle.blocked?(peer)
      Throttle.failed(peer)
      assert Throttle.blocked?(peer)
      refute Throttle.blocked?({10, 9, 9, 8})
    end

    test "an old window starts over" do
      peer = {10, 1, 1, 1}
      old = System.monotonic_time(:millisecond) - 61_000
      :ets.insert(Throttle, {peer, 50, old})
      refute Throttle.blocked?(peer)
      Throttle.failed(peer)
      assert [{^peer, 1, _}] = :ets.lookup(Throttle, peer)
    end

    test "a full bucket table evicts the least recently used, never every bucket" do
      # 9,999 drained buckets, then a sender's, drained last.
      for i <- 1..9_999, do: 1 = Throttle.take({:k, i}, 1, 0.001, 1)
      assert 5 = Throttle.take({:signals, "sender"}, 5, 0.001, 5)
      # New keys past the bound push out the oldest, not the sender's.
      for i <- 1..2_000, do: Throttle.take({:new, i}, 1, 0.001, 1)
      assert 0 = Throttle.take({:signals, "sender"}, 1, 0.001, 5)
      assert 0 = Throttle.take({:new, 2_000}, 1, 0.001, 1)
      assert 1 = Throttle.take({:k, 1}, 1, 0.001, 1)
    end

    test "buckets that have refilled go first" do
      for i <- 1..9_999, do: 1 = Throttle.take({:k, i}, 1, 0.001, 1)
      # The newest ten refill at once: evicting them loses nothing.
      for i <- 9_990..9_999, do: Throttle.take({:k, i}, 0, 1_000_000_000, 1)
      Process.sleep(2)
      assert 1 = Throttle.take({:new, 1}, 1, 0.001, 1)
      assert 1 = Throttle.take({:new, 2}, 1, 0.001, 1)
      buckets = Throttle.Buckets
      refute :ets.member(buckets, {:k, 9_999})
      assert :ets.member(buckets, {:k, 9_000})
      refute :ets.member(buckets, {:k, 1})
      assert :ets.member(buckets, {:new, 2})
    end

    test "a key holds no slice and no long name, whatever the caller" do
      body = :binary.copy("b", 100_000)
      slice = binary_part(body, 10, 200)
      long = binary_part(body, 0, 50_000)
      assert 1 = Throttle.take({:signals, "sender", slice}, 1, 0.001, 1)
      assert 1 = Throttle.take({:signals, "sender", long}, 1, 0.001, 1)
      # The same name finds the same bucket.
      assert 0 = Throttle.take({:signals, "sender", long}, 1, 0.001, 1)

      for {key, _, _, _, _} <- :ets.tab2list(Throttle.Buckets), part <- Tuple.to_list(key) do
        if is_binary(part), do: assert(:binary.referenced_byte_size(part) <= 255)
      end

      assert :ets.member(Throttle.Buckets, {:signals, "sender", slice})
      hashed = {:signals, "sender", {:sha256, :crypto.hash(:sha256, long)}}
      assert :ets.member(Throttle.Buckets, hashed)

      Throttle.failed({:peer, long})
      assert [{{:peer, {:sha256, _}}, 1, _}] = :ets.tab2list(Throttle)
    end

    test "every reader finds a long key where take/5 put it" do
      # An identity over 255 bytes (issuer|subject), as a signed-in approver's.
      identity = String.duplicate("i", 200) <> "|" <> String.duplicate("s", 200)
      key = {:approvals_signed_in, identity}
      refute Throttle.known?(key, :approvals)
      assert 1 = Throttle.take(key, 1, 0.001, 1, :approvals)
      assert Throttle.known?(key, :approvals)
      refute Throttle.room?(key, 0.001, 1, :approvals)
    end

    test "keys anyone can make never push out a sender's bucket" do
      assert 5 = Throttle.take({:requests, "sender"}, 5, 0.001, 5)
      for i <- 1..10_001, do: Throttle.take({:addr, i}, 1, 0.001, 1, :open)
      assert 0 = Throttle.take({:requests, "sender"}, 1, 0.001, 5)
    end
  end
end
