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
  end

  describe "OTLP wire counts" do
    import Bitwise

    # A length-delimited field (wire type 2).
    defp ld(field, inner), do: <<field <<< 3 ||| 2, byte_size(inner)>> <> inner

    test "counts resources, scopes and records; other fields are skipped" do
      # One resource holding one scope holding two records: 4 items.
      records = ld(2, "") <> ld(2, "")
      resource = ld(2, records)
      # A varint field, a fixed64 field and a fixed32 field alongside.
      other = <<3 <<< 3 ||| 0, 150, 1, 4 <<< 3 ||| 1, 0::64, 5 <<< 3 ||| 5, 0::32>>
      body = ld(1, resource) <> other

      assert :ok = Limits.check_otlp(body, 4)
      assert {:error, "OTLP request has more than 3 items"} = Limits.check_otlp(body, 3)
    end

    test "malformed wire data is an error, never a crash" do
      assert :error = Limits.check_otlp(<<0x0A, 10, 1, 2>>)
      assert :error = Limits.check_otlp(<<3 <<< 3 ||| 3>>)

      assert :error =
               Limits.check_otlp(<<0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF>>)

      assert :error = Limits.check_otlp(<<4 <<< 3 ||| 1, 0::16>>)
      assert :ok = Limits.check_otlp(<<>>)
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
  end
end
