defmodule HealProtocol.JSONTest do
  use ExUnit.Case, async: true

  alias Google.Protobuf.Struct
  alias HealProtocol.JSON

  test "round trip" do
    m = %{"a" => 1.0, "b" => [true, nil, "x"], "c" => %{"d" => "e"}}
    assert m == m |> JSON.to_struct() |> Struct.encode() |> Struct.decode() |> JSON.from_struct()
  end

  # Bytes a peer can send: a FieldsEntry with a key and no value, a Value with
  # no kind, and empty nested struct and list values. None of them may crash.
  test "a map entry without a value, or a value without a kind, reads as nil" do
    no_value = <<0x0A, 3, 0x0A, 1, ?a>>
    no_kind = <<0x0A, 5, 0x0A, 1, ?b, 0x12, 0>>
    empty_struct = <<0x0A, 7, 0x0A, 1, ?c, 0x12, 2, 0x2A, 0>>
    list_of_nothing = <<0x0A, 9, 0x0A, 1, ?d, 0x12, 4, 0x32, 2, 0x0A, 0>>
    nested_no_value = <<0x0A, 12, 0x0A, 1, ?e, 0x12, 7, 0x2A, 5, 0x0A, 3, 0x0A, 1, ?f>>

    bytes = no_value <> no_kind <> empty_struct <> list_of_nothing <> nested_no_value

    assert JSON.from_struct(Struct.decode(bytes)) == %{
             "a" => nil,
             "b" => nil,
             "c" => %{},
             "d" => [nil],
             "e" => %{"f" => nil}
           }
  end
end
