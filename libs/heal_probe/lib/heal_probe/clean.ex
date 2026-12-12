defmodule HealProbe.Clean do
  @moduledoc """
  Makes a signal safe to send, where it enters the probe (`HealProbe.Collector.push/1`).

  Protobuf strings must be valid UTF-8: one signal with bad bytes would make
  every batch it sits in fail to encode, and the link would reconnect forever.
  So every string a signal carries (source, subject, data keys and values) is
  made valid UTF-8, bad bytes (and NUL) becoming U+FFFD, and cut to a bounded number
  of bytes.
  Data is cut to a bounded depth and size; what doesn't fit is left out.
  """

  alias HealCore.Signal

  # Bytes. Within the healer's own caps (255 for source and subject, 4096
  # for a data string), so the healer keeps what the probe sends.
  @name_chars 200
  @max_signal_bytes 64 * 1024
  @value_chars 1_000
  @max_depth 8
  # 65: a histogram vital with the most bounds Vitals allows (64) sends 65
  # buckets, and the healer's own cut (Triage data_max_entries) is 65 too.
  @max_entries 65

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

  @doc """
  A string made valid UTF-8 (bad bytes, and NUL, become U+FFFD, as in the
  SDKs) and cut to at most `max` bytes, never splitting a character.

  Bytes, not characters or graphemes: one grapheme can be a base character
  followed by any number of combining marks, so a cap in graphemes doesn't
  bound the size. Only a prefix of `4 * max` bytes is looked at, so a huge
  value costs no more than a short one (cleaning only grows a string). The
  healer's `Healer.LogText.cap/2` cuts the same way.
  """
  @spec text(binary(), non_neg_integer()) :: String.t()
  def text(bin, max) when is_binary(bin) and is_integer(max) and max >= 0 do
    bin
    |> prefix(4 * max)
    |> String.replace_invalid("�")
    |> String.replace(<<0>>, "�")
    |> cut(max)
  end

  defp prefix(bin, n) when byte_size(bin) <= n, do: bin
  defp prefix(bin, n), do: binary_part(bin, 0, n)

  # At most n bytes of valid UTF-8: back off from n over continuation bytes
  # (10xxxxxx) to the start of the character that crosses the cut.
  defp cut(bin, n) when byte_size(bin) <= n, do: bin
  defp cut(bin, n), do: binary_part(bin, 0, boundary(bin, n))

  defp boundary(bin, n) do
    case :binary.at(bin, n) do
      b when Bitwise.band(b, 0xC0) == 0x80 -> boundary(bin, n - 1)
      _ -> n
    end
  end

  @doc """
  Whether a (cleaned) signal can go to the healer: it encodes, and is at most
  64 KiB once encoded. The link drops any other, so the collector doesn't
  buffer it at all.
  """
  @spec sendable?(Signal.t()) :: boolean()
  def sendable?(%Signal{} = s), do: wire_size(s) != :error

  @doc "A sendable signal's size once encoded (`sendable?/1`), or `:error`."
  @spec wire_size(Signal.t()) :: {:ok, non_neg_integer()} | :error
  def wire_size(%Signal{} = s) do
    size = s |> HealProtocol.Convert.signal_to_wire() |> Protobuf.encode() |> byte_size()
    if size <= @max_signal_bytes, do: {:ok, size}, else: :error
  rescue
    _ -> :error
  end

  @doc """
  A peer-supplied value (from the healer, or whatever answers as it) made
  safe to log: quoted and escaped like `inspect/1`, so CR/LF and other control
  characters can't forge log lines, and bounded to #{@name_chars} bytes of text
  (before escaping).
  """
  @spec quoted(term()) :: String.t()
  def quoted(bin) when is_binary(bin), do: bin |> text(@name_chars) |> inspect()

  def quoted(term),
    do: term |> inspect(limit: 5, printable_limit: @name_chars) |> text(2 * @name_chars)

  @doc """
  Only the type of an error or crash reason, as bounded text: an exception's
  module, an atom, or the leading atom of a tuple (unwrapped up to three
  levels, so `{{:badmatch, value}, stacktrace}` is `"badmatch"`); `"other"`
  for anything else. Data terms and exception messages can quote process
  state or secrets, so they never leave the app.
  """
  @spec reason_type(term()) :: String.t()
  def reason_type(reason), do: reason |> tag(3) |> text(@name_chars)

  defp tag(%{__exception__: true, __struct__: module}, _depth), do: inspect(module)
  defp tag(reason, _depth) when is_atom(reason) and not is_nil(reason), do: Atom.to_string(reason)

  defp tag(reason, depth) when is_tuple(reason) and tuple_size(reason) > 0 and depth > 0,
    do: tag(elem(reason, 0), depth - 1)

  defp tag(_reason, _depth), do: "other"

  # Atoms are kept as atoms (fingerprints use their string form) unless their
  # text needs cleaning.
  defp name(a) when is_atom(a) do
    t = Atom.to_string(a)

    if String.valid?(t) and byte_size(t) <= @name_chars and not String.contains?(t, <<0>>),
      do: a,
      else: text(t, @name_chars)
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
