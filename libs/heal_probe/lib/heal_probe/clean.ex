defmodule HealProbe.Clean do
  @moduledoc """
  Makes a signal safe to send, where it enters the probe (`HealProbe.Collector.push/1`).

  Protobuf strings must be valid UTF-8: one signal with bad bytes would make
  every batch it sits in fail to encode, and the link would reconnect forever.
  So every string a signal carries (source, subject, data keys and values) is
  made valid UTF-8, bad bytes becoming U+FFFD, and cut to a bounded length.
  Data is cut to a bounded depth and size; what doesn't fit is left out.
  """

  alias HealCore.Signal

  @name_chars 200
  @value_chars 1_000
  @max_depth 8
  @max_entries 64

  @doc "The signal with every string valid UTF-8 and bounded."
  @spec signal(Signal.t()) :: Signal.t()
  def signal(%Signal{} = s) do
    %{
      s
      | source: name(s.source),
        subject: if(s.subject == nil, do: nil, else: name(s.subject)),
        data: data(s.data, 0)
    }
  end

  @doc "A string made valid UTF-8 (bad bytes become U+FFFD) and cut to `max` characters."
  @spec text(binary(), pos_integer()) :: String.t()
  def text(bin, max) when is_binary(bin),
    do: bin |> String.replace_invalid("�") |> String.slice(0, max)

  # Atoms are kept as atoms (fingerprints use their string form) unless their
  # text needs cleaning.
  defp name(a) when is_atom(a) do
    t = Atom.to_string(a)
    if String.valid?(t) and String.length(t) <= @name_chars, do: a, else: text(t, @name_chars)
  end

  defp name(b) when is_binary(b), do: text(b, @name_chars)
  defp name(other), do: other |> inspect(limit: 5) |> text(@name_chars)

  defp data(map, depth) when is_map(map) and depth < @max_depth do
    map
    |> Enum.take(@max_entries)
    |> Map.new(fn {k, v} -> {key(k), value(v, depth + 1)} end)
  end

  defp data(_map, _depth), do: %{}

  defp key(k) when is_binary(k), do: text(k, @name_chars)
  defp key(k) when is_atom(k), do: name(k)
  defp key(k), do: k |> inspect(limit: 5) |> text(@name_chars)

  defp value(v, _depth) when is_binary(v), do: text(v, @value_chars)
  defp value(v, depth) when is_map(v), do: data(v, depth)

  defp value(v, depth) when is_list(v) and depth < @max_depth,
    do: v |> Enum.take(@max_entries) |> Enum.map(&value(&1, depth + 1))

  defp value(v, _depth) when is_list(v), do: []
  defp value(v, _depth) when is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp value(v, _depth) when is_atom(v), do: v |> Atom.to_string() |> text(@value_chars)
  defp value(v, _depth), do: v |> inspect(limit: 5) |> text(@value_chars)
end
