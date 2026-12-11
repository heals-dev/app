defmodule Healer.LogTextTest do
  use ExUnit.Case, async: true

  alias Healer.LogText

  test "strings are quoted, escaped and bounded" do
    assert LogText.quoted("a\r\nb") == ~S("a\r\nb")
    assert LogText.quoted(<<"x", 0xFF>>) == ~S("x�")
    assert String.length(LogText.quoted(String.duplicate("x", 10_000))) <= 202
  end

  test "other terms are inspected and bounded" do
    assert LogText.quoted({:invalid_signal, :patient}) == "{:invalid_signal, :patient}"
    assert String.length(LogText.quoted(Enum.to_list(1..10_000))) <= 400
    refute LogText.quoted({:x, "a\nb"}) =~ "\n"
  end

  # One grapheme: a base character and many combining marks.
  defp one_grapheme(marks), do: "a" <> String.duplicate("\u0301", marks)

  test "cap bounds bytes, not graphemes, and never splits a character" do
    huge = one_grapheme(100_000)
    assert String.length(huge) == 1
    assert byte_size(LogText.cap(huge, 1024)) <= 1024
    assert String.valid?(LogText.cap(huge, 1024))

    # "é" is 2 bytes, "€" 3: a cut that falls inside one backs off to its start.
    assert LogText.cap("aé", 2) == "a"
    assert LogText.cap("a€b", 3) == "a"
    assert LogText.cap("a€b", 4) == "a€"
    assert LogText.cap("short", 256) == "short"
    assert LogText.cap("x", 0) == ""
  end

  test "cap makes the value storable: invalid UTF-8 and NUL become U+FFFD" do
    assert LogText.cap(<<"x", 0xFF, 0, "y">>, 100) == "x\uFFFD\uFFFDy"
    # The replacement is 3 bytes: the cap holds after it.
    assert byte_size(LogText.cap(:binary.copy(<<0>>, 100), 10)) <= 10
  end

  test "quoted bounds bytes, not graphemes" do
    assert byte_size(LogText.quoted(one_grapheme(100_000))) < 1_000
  end
end
