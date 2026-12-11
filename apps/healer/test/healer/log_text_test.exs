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
end
