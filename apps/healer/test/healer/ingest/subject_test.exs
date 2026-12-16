defmodule Healer.Ingest.SubjectTest do
  use ExUnit.Case, async: true

  alias Healer.Ingest.Subject

  test "a specific exception type is the subject alone" do
    assert Subject.of("*net.OpError", "dial tcp 10.0.0.7:5432: refused", "span") == "*net.OpError"
    assert Subject.of("KeyError", "'user'", "span") == "KeyError"
  end

  test "without a type, the fallback" do
    assert Subject.of(nil, "boom", "GET /orders") == "GET /orders"
    assert Subject.of("", "boom", nil) == nil
  end

  test "a generic type takes the message's shape, so unrelated errors are apart" do
    a =
      Subject.of("*errors.errorString", "connection to 10.0.0.7:5432 refused after 3 tries", "x")

    b =
      Subject.of("*errors.errorString", "connection to 10.1.2.9:6000 refused after 12 tries", "x")

    c = Subject.of("*errors.errorString", "payment declined", "x")

    assert a == "*errors.errorString: connection to <ip> refused after <n> tries"
    assert a == b
    assert c == "*errors.errorString: payment declined"
    refute a == c
  end

  test "ids, hex, quoted strings and whitespace are replaced or collapsed" do
    shape =
      Subject.shape(
        ~s(order 3f2a9c1e-1b2c-4d5e-8f90-a1b2c3d4e5f6 for "alice"   failed: tx 0xdeadbeef01 at 'x')
      )

    assert shape == "order <id> for <s> failed: tx <hex> at <s>"
  end

  test "a generic type with no message, or an empty shape, stays the type" do
    assert Subject.of("Exception", nil, "x") == "Exception"
    assert Subject.of("Exception", "   ", "x") == "Exception"
  end

  test "the shape is bounded and printable" do
    shape = Subject.shape(String.duplicate("abc ", 2_000) <> "\u0000\n")
    assert byte_size(shape) <= 120
    assert shape =~ ~r/\A[\x20-\x7e]*\z/
  end
end
