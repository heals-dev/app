defmodule HealCore.RemedyTest do
  use ExUnit.Case, async: true

  alias HealCore.Remedy

  defmodule Good do
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :noop,
        domain: :app,
        level: 1,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Does nothing."
      }

    def validate(params), do: {:ok, params}
    def apply(_params), do: {:ok, nil}
    def rollback(_undo), do: :ok
  end

  defmodule BadLevel do
    @behaviour HealCore.Remedy
    def describe, do: %{Good.describe() | level: 9}
    def validate(params), do: {:ok, params}
    def apply(_params), do: {:ok, nil}
    def rollback(_undo), do: :ok
  end

  defmodule NoRollback do
    def describe, do: Good.describe()
    def validate(params), do: {:ok, params}
    def apply(_params), do: {:ok, nil}
  end

  test "descriptor/1 returns the checked descriptor" do
    assert {:ok, %{name: :noop, level: 1, reversibility: :reversible}} = Remedy.descriptor(Good)
  end

  test "descriptor/1 rejects an out-of-range level" do
    assert {:error, {:invalid_descriptor, BadLevel, :level, 9}} = Remedy.descriptor(BadLevel)
  end

  test "descriptor/1 rejects a module missing callbacks" do
    assert {:error, {:missing_callbacks, NoRollback, [rollback: 1]}} =
             Remedy.descriptor(NoRollback)
  end

  test "descriptor/1 rejects a module that does not exist" do
    assert {:error, {:not_loaded, Nope.Missing}} = Remedy.descriptor(Nope.Missing)
  end
end
