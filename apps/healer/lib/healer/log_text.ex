defmodule Healer.LogText do
  @moduledoc """
  Peer-supplied values (patient names, principals, sources, subjects,
  reasons, ids, exception messages) made safe to put in a log line.

  Every log line that carries such a value goes through `quoted/1`, the
  healer's counterpart of `HealProbe.Clean.quoted/1`.
  """

  @chars 200

  @doc """
  `value` quoted and escaped like `inspect/1`, so CR/LF and other control
  characters can't forge log lines, and bounded to about #{@chars}
  characters. Invalid UTF-8 becomes U+FFFD.
  """
  @spec quoted(term()) :: String.t()
  def quoted(bin) when is_binary(bin), do: bin |> text(@chars) |> inspect()

  def quoted(term),
    do: term |> inspect(limit: 5, printable_limit: @chars) |> text(2 * @chars)

  # Only a bounded prefix is looked at, so a huge value costs no more than a
  # short one.
  defp text(bin, max) do
    bin
    |> binary_part(0, min(byte_size(bin), 4 * max))
    |> String.replace_invalid("�")
    |> String.slice(0, max)
  end
end
