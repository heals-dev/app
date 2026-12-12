defmodule HealProbe.CleanTest do
  use ExUnit.Case, async: true

  alias HealProbe.Clean

  defp vital(data) do
    {:ok, s} = HealCore.Signal.new(patient: "p", kind: :vital, source: "v", data: data)
    s
  end

  test "a histogram with the most bounds a vital may have (64) keeps all 65 buckets" do
    bounds = Enum.map(1..64, &(&1 * 10))
    buckets = Enum.to_list(1..65)
    data = %{"count" => 2_145, "value" => 1.5, "bounds" => bounds, "buckets" => buckets}

    assert Clean.signal(vital(data)).data == data
  end

  test "a longer list is still cut" do
    assert %{"l" => l} = Clean.signal(vital(%{"l" => Enum.to_list(1..1_000)})).data
    assert l == Enum.to_list(1..65)
  end
end
