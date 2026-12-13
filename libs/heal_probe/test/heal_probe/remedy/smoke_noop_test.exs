defmodule HealProbe.Remedy.SmokeNoopTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias HealProbe.Remedy.SmokeNoop

  test "a valid level 0, reversible remedy that takes no params" do
    assert {:ok,
            %{name: :smoke_noop, level: 0, reversibility: :reversible, blast_radius: :process}} =
             HealCore.Remedy.descriptor(SmokeNoop)

    assert SmokeNoop.validate(%{}) == {:ok, %{}}

    assert SmokeNoop.validate(%{"pid" => "<0.1.0>"}) ==
             {:error, {:invalid_params, %{"pid" => "<0.1.0>"}}}
  end

  test "applies and undoes nothing, saying so" do
    log =
      capture_log(fn ->
        assert {:ok, :smoke_noop} = SmokeNoop.apply(%{})
        assert SmokeNoop.rollback(:smoke_noop) == :ok
      end)

    assert log =~ "smoke_noop applied" and log =~ "smoke_noop undone"
  end
end
