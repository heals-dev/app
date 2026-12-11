defmodule Heals.Text do
  @moduledoc """
  Strings from a server (the healer, an OpenID provider) made safe to print
  on a terminal. What a server relays comes from others (a probe's signal
  subject, an approver's reason), and a terminal acts on control sequences:
  an escape sequence could rewrite or hide what `heals show` displays.

  `clean/2` replaces with `?` every C0 and C1 control character (ESC, CSI,
  OSC, newlines and tabs included), DEL, the Unicode bidirectional controls
  and other invisible format characters (which reorder or hide text), and
  bytes that aren't UTF-8; other characters, accented letters included,
  are kept. Strings are cut to `max` characters (default #{2_048}), marked
  with `…`.
  """

  @max 2_048

  # C0, DEL and C1 controls; bidi embeddings, overrides, isolates and marks;
  # zero-width and other format characters; line and paragraph separators.
  @unsafe ~r/[\x{0}-\x{1f}\x{7f}-\x{9f}\x{ad}\x{61c}\x{180e}\x{200b}-\x{200f}\x{2028}-\x{202e}\x{2060}-\x{206f}\x{feff}\x{fff9}-\x{fffb}]/u

  @doc "A string safe to print: see the module doc."
  @spec clean(term(), pos_integer()) :: String.t()
  def clean(term, max \\ @max)

  def clean(text, max) when is_binary(text) do
    text = text |> String.replace_invalid("?") |> String.replace(@unsafe, "?")

    if String.length(text) > max, do: String.slice(text, 0, max) <> "…", else: text
  end

  def clean(nil, _max), do: ""
  def clean(term, max) when is_number(term) or is_boolean(term), do: clean(to_string(term), max)
  def clean(term, max) when is_atom(term), do: clean(Atom.to_string(term), max)
  def clean(term, max), do: clean(inspect(term), max)

  @doc """
  A decoded JSON answer with every string in it (map keys included)
  cleaned, so nothing printed from it can carry a control sequence.
  """
  @spec tree(term()) :: term()
  def tree(s) when is_binary(s), do: clean(s)
  def tree(list) when is_list(list), do: Enum.map(list, &tree/1)
  def tree(%{} = map), do: Map.new(map, fn {k, v} -> {tree(k), tree(v)} end)
  def tree(other), do: other
end
