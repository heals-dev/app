defmodule HealProtocol.JSON do
  @moduledoc """
  Converts between plain JSON-like Elixir terms and `Google.Protobuf.Struct`.

  Keys become strings. Atoms other than `true`, `false` and `nil` become
  strings. Integers come back as floats, as in JSON.

  `from_struct/1` is total over anything the protobuf decoder can produce
  from peer bytes: a map entry or list item with no value (or no kind) reads
  as `nil`, never a crash.
  """

  alias Google.Protobuf.{ListValue, Struct, Value}

  @spec to_struct(map()) :: Struct.t()
  def to_struct(map) when is_map(map) do
    %Struct{fields: Map.new(map, fn {k, v} -> {to_string(k), to_value(v)} end)}
  end

  @spec from_struct(Struct.t() | nil) :: map()
  def from_struct(nil), do: %{}

  def from_struct(%Struct{fields: fields}),
    do: Map.new(fields, fn {k, v} -> {k, from_value(v)} end)

  defp to_value(nil), do: %Value{kind: {:null_value, :NULL_VALUE}}
  defp to_value(b) when is_boolean(b), do: %Value{kind: {:bool_value, b}}
  defp to_value(n) when is_number(n), do: %Value{kind: {:number_value, n / 1}}
  defp to_value(s) when is_binary(s), do: %Value{kind: {:string_value, s}}
  defp to_value(a) when is_atom(a), do: %Value{kind: {:string_value, Atom.to_string(a)}}

  defp to_value(l) when is_list(l),
    do: %Value{kind: {:list_value, %ListValue{values: Enum.map(l, &to_value/1)}}}

  defp to_value(m) when is_map(m), do: %Value{kind: {:struct_value, to_struct(m)}}

  defp from_value(%Value{kind: {:null_value, _}}), do: nil
  defp from_value(%Value{kind: {:bool_value, b}}), do: b
  defp from_value(%Value{kind: {:number_value, n}}), do: n
  defp from_value(%Value{kind: {:string_value, s}}), do: s

  defp from_value(%Value{kind: {:list_value, %ListValue{values: vs}}}),
    do: Enum.map(vs, &from_value/1)

  defp from_value(%Value{kind: {:struct_value, s}}), do: from_struct(s)
  # A map entry without a value decodes to nil; a Value without a kind too.
  defp from_value(%Value{kind: nil}), do: nil
  defp from_value(nil), do: nil
end
