defmodule Heals.Text do
  @moduledoc """
  Strings from a server (the healer, an OpenID provider) made safe to print
  on a terminal. What a server relays comes from others (a probe's signal
  subject, an approver's reason), and a terminal acts on control sequences:
  an escape sequence could rewrite or hide what `heals show` displays.

  `clean/2` replaces with `?` every C0 and C1 control character (ESC, CSI,
  OSC, newlines and tabs included), DEL, and bytes that aren't UTF-8.

  Characters that print as nothing, or as a plain space, are shown by code
  point, as `<U+200B>`: the Unicode bidirectional controls and every other
  format character (zero-width ones, tags), line and paragraph separators,
  private-use characters, variation selectors, fillers and other default
  ignorable characters, and spaces other than the ASCII one. An approver
  then sees that `admin<U+200B>` is not `admin`, and which character it
  holds. Other characters, accented letters included, are kept.

  A run of two or more spaces is shown as its length, `<12 spaces>`: padding
  could otherwise push the rest of a string to the start of a new terminal
  row, where it would look like a row of its own.

  Strings are cut to `max` characters (default #{2_048}; `:infinity`: not
  cut), marked with `…`; `cut?/1` says whether any string in a term would be.
  """

  @max 2_048

  # C0, DEL and C1 controls.
  @controls ~r/[\x{0}-\x{1f}\x{7f}-\x{9f}]/u

  # Format characters (Cf: bidi controls, zero-width characters, tags and
  # the rest), line and paragraph separators, private use; the default
  # ignorable characters outside Cf (combining grapheme joiner, Hangul and
  # Khmer fillers, Mongolian and other variation selectors, unassigned
  # ignorables); spaces other than U+0020 and the blank braille pattern.
  @invisible ~r/[\p{Cf}\p{Zl}\p{Zp}\p{Co}\x{a0}\x{1680}\x{2000}-\x{200a}\x{202f}\x{205f}\x{3000}\x{34f}\x{115f}\x{1160}\x{17b4}\x{17b5}\x{180b}-\x{180f}\x{2065}\x{2800}\x{3164}\x{fe00}-\x{fe0f}\x{ffa0}\x{fff0}-\x{fff8}\x{e0000}-\x{e0fff}]/u

  @doc "A string safe to print: see the module doc."
  @spec clean(term(), pos_integer() | :infinity) :: String.t()
  def clean(term, max \\ @max)

  def clean(text, max) when is_binary(text) do
    text =
      text
      |> String.replace_invalid("?")
      |> String.replace(@controls, "?")
      |> String.replace(@invisible, &code_point/1)
      |> String.replace(~r/ {2,}/, &"<#{byte_size(&1)} spaces>")

    if is_integer(max) and String.length(text) > max,
      do: String.slice(text, 0, max) <> "…",
      else: text
  end

  def clean(nil, _max), do: ""
  def clean(term, max) when is_number(term) or is_boolean(term), do: clean(to_string(term), max)
  def clean(term, max) when is_atom(term), do: clean(Atom.to_string(term), max)
  def clean(term, max), do: clean(inspect(term), max)

  defp code_point(<<c::utf8>>),
    do: "<U+" <> String.pad_leading(Integer.to_string(c, 16), 4, "0") <> ">"

  @doc """
  A decoded JSON answer with every string in it (map keys included)
  cleaned, so nothing printed from it can carry a control sequence.
  """
  @spec tree(term(), pos_integer() | :infinity) :: term()
  def tree(term, max \\ @max)
  def tree(s, max) when is_binary(s), do: clean(s, max)
  def tree(list, max) when is_list(list), do: Enum.map(list, &tree(&1, max))
  def tree(%{} = map, max), do: Map.new(map, fn {k, v} -> {tree(k, max), tree(v, max)} end)
  def tree(other, _max), do: other

  @doc "Whether `tree/1` would cut any string in `term` (map keys included)."
  @spec cut?(term()) :: boolean()
  def cut?(s) when is_binary(s), do: String.length(clean(s, :infinity)) > @max
  def cut?(list) when is_list(list), do: Enum.any?(list, &cut?/1)
  def cut?(%{} = map), do: Enum.any?(map, fn {k, v} -> cut?(k) or cut?(v) end)
  def cut?(_other), do: false
end
