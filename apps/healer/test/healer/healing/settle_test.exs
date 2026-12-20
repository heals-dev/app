defmodule Healer.Healing.SettleTest do
  use ExUnit.Case, async: true

  alias Healer.Healing.Executor

  test "a finite settle window gives one verdict after grace plus settle" do
    assert Executor.settle_plan(30_000, 10_000, 60_000) == {:verify, 40_000}
  end

  test "no settle limit keeps observing after grace, with no verdict timer" do
    assert Executor.settle_plan(:infinity, 10_000, 60_000) == {:observe, 70_000}
  end
end
