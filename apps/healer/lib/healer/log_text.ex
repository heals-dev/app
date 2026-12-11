defmodule Healer.LogText do
  @moduledoc """
  Peer-supplied values (patient names, principals, sources, subjects,
  reasons, ids, details, exception messages) made safe to put in a log line
  or a stored record.

  Every log line that carries such a value goes through `quoted/1`, the
  healer's counterpart of `HealProbe.Clean.quoted/1`. Every peer string that
  is stored goes through `cap/2`.

  Bounds are in bytes, never in characters or graphemes: one grapheme can be
  a base character followed by any number of combining marks, so a cap in
  graphemes doesn't bound the size.
  """

  @bytes 200

  @doc """
  `value` quoted and escaped like `inspect/1`, so CR/LF and other control
  characters can't forge log lines, and bounded to #{@bytes} bytes of text
  (before escaping). Invalid UTF-8 becomes U+FFFD.
  """
  @spec quoted(term()) :: String.t()
  def quoted(bin) when is_binary(bin), do: bin |> cap(@bytes) |> inspect()

  def quoted(term),
    do: term |> inspect(limit: 5, printable_limit: @bytes) |> cap(2 * @bytes)

  @doc """
  `value` made storable and bounded: valid UTF-8 (invalid bytes become
  U+FFFD), no NUL (which Postgres text refuses; it becomes U+FFFD too), and
  at most `max` bytes, cut on a character boundary.

  Only a prefix of `4 * max` bytes is looked at, so a huge value costs no
  more than a short one: cleaning only grows a string, so nothing past that
  prefix can reach the result.
  """
  @spec cap(binary(), non_neg_integer()) :: String.t()
  def cap(bin, max) when is_binary(bin) and is_integer(max) and max >= 0 do
    bin
    |> prefix(4 * max)
    |> String.replace_invalid("�")
    |> String.replace(<<0>>, "�")
    |> cut(max)
  end

  defp prefix(bin, n) when byte_size(bin) <= n, do: bin
  defp prefix(bin, n), do: binary_part(bin, 0, n)

  # At most n bytes of valid UTF-8, never splitting a character: back off
  # from n over continuation bytes (10xxxxxx) to the start of the character
  # that crosses the cut.
  defp cut(bin, n) when byte_size(bin) <= n, do: bin
  defp cut(bin, n), do: binary_part(bin, 0, boundary(bin, n))

  defp boundary(_bin, 0), do: 0

  defp boundary(bin, n) do
    case :binary.at(bin, n) do
      b when Bitwise.band(b, 0xC0) == 0x80 -> boundary(bin, n - 1)
      _ -> n
    end
  end
end
