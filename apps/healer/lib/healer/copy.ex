defmodule Healer.Copy do
  @moduledoc """
  Detaches peer strings from the message they were decoded from.

  A decoder (protobuf, Jason) returns each string as a slice of the message
  it read. A slice keeps the whole message alive, so a short name kept for
  the session's or incident's lifetime would keep its megabytes of message
  with it. What the healer keeps from a peer goes through `deep/1` first:
  every binary in it becomes a copy of just its own bytes.
  """

  @doc "`term` with every binary in it (in maps, lists, tuples, structs) copied."
  @spec deep(term()) :: term()
  def deep(b) when is_binary(b), do: :binary.copy(b)
  def deep(list) when is_list(list), do: deep_list(list)

  def deep(%_{} = struct),
    do: struct |> Map.from_struct() |> deep() |> then(&struct(struct.__struct__, &1))

  def deep(map) when is_map(map), do: Map.new(map, fn {k, v} -> {deep(k), deep(v)} end)
  def deep(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> deep() |> List.to_tuple()
  def deep(other), do: other

  # Handles improper lists too.
  defp deep_list([h | t]), do: [deep(h) | deep_list(t)]
  defp deep_list([]), do: []
  defp deep_list(tail), do: deep(tail)
end
