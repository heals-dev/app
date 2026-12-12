defmodule Healer.Ingest.AccessTest do
  @moduledoc "Ingest tokens: their principals and how they are checked."
  use ExUnit.Case, async: true

  alias Healer.Ingest.Access

  @a String.duplicate("a", 32)
  @b String.duplicate("b", 32)
  @c String.duplicate("c", 32)

  defp principal(cfg, token) do
    {:ok, grant} = Access.grant(cfg, token)
    grant.principal
  end

  test "a token's principal doesn't depend on its place in the list" do
    all = [tokens: [%{token: @a, patients: :any}, %{token: @b, patients: ["checkout"]}]]
    b = principal(all, @b)
    assert b =~ ~r/\Aingest:[0-9a-f]{12}\z/

    # Revoking the first token (removing its entry) or reordering leaves the
    # second with its own principal; nobody takes the first one's.
    assert principal([tokens: [%{token: @b, patients: ["checkout"]}]], @b) == b
    reordered = [tokens: [%{token: @b, patients: ["checkout"]}, %{token: @a, patients: :any}]]
    assert principal(reordered, @b) == b
    assert principal(reordered, @a) == principal(all, @a)
    refute principal(all, @a) == b
  end

  test "an entry's id names its principal; ids are checked and unique" do
    cfg = [
      tokens: [%{token: @a, patients: :any, id: "shop-collector"}, %{token: @b, patients: :any}]
    ]

    assert Access.validate(cfg) == :ok
    assert principal(cfg, @a) == "ingest:shop-collector"
    assert principal([token: @c], @c) == "ingest:token"

    for bad <- ["", "Shop", "a b", "token", String.duplicate("x", 33), :atom] do
      assert {:error, msg} = Access.validate(tokens: [%{token: @a, patients: :any, id: bad}])
      assert msg =~ "id"
    end

    dup = [tokens: [%{token: @a, patients: :any, id: "x"}, %{token: @b, patients: :any, id: "x"}]]
    assert {:error, _} = Access.validate(dup)
    same = [tokens: [%{token: @a, patients: :any}, %{token: @a, patients: ["checkout"]}]]
    assert {:error, _} = Access.validate(same)

    # One token value twice, under different ids or as the short form too.
    ids = [
      tokens: [
        %{token: @a, patients: ["checkout"], id: "one"},
        %{token: @a, patients: :any, id: "two"}
      ]
    ]

    assert {:error, "HTTP ingest tokens must differ" <> _} = Access.validate(ids)

    short = [token: @a, tokens: [%{token: @a, patients: ["checkout"], id: "one"}]]
    assert {:error, "HTTP ingest tokens must differ" <> _} = Access.validate(short)
  end
end
