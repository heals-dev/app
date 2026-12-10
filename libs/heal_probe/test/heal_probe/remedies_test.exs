defmodule HealProbe.RemediesTest do
  use ExUnit.Case, async: false

  defmodule Counter do
    @moduledoc false
    @behaviour HealCore.Remedy

    def describe,
      do: %{
        name: :bump,
        domain: :app,
        level: 1,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Add to a test counter."
      }

    def validate(%{by: by}) when is_integer(by) and by > 0, do: {:ok, %{by: by}}
    def validate(params), do: {:error, {:invalid_params, params}}

    def apply(%{by: by}) do
      Agent.update(__MODULE__, &(&1 + by))
      {:ok, by}
    end

    def rollback(by) do
      Agent.update(__MODULE__, &(&1 - by))
      :ok
    end
  end

  defmodule SameName do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe, do: Counter.describe()
    def validate(p), do: {:ok, p}
    def apply(_), do: {:ok, nil}
    def rollback(_), do: :ok
  end

  setup do
    start_supervised!(%{id: Counter, start: {Agent, :start_link, [fn -> 0 end, [name: Counter]]}})
    :ok
  end

  test "runs a registered remedy and rolls it back with its token" do
    start_supervised!({HealProbe, remedies: [Counter]})

    assert [%{name: :bump, reversibility: :reversible}] = HealProbe.remedies()
    assert {:ok, {:bump, 3} = token} = HealProbe.run(:bump, %{by: 3})
    assert Agent.get(Counter, & &1) == 3
    assert :ok = HealProbe.rollback(token)
    assert Agent.get(Counter, & &1) == 0
  end

  test "refuses a remedy that isn't on the allow-list" do
    start_supervised!({HealProbe, remedies: [Counter]})
    assert {:error, {:unknown_remedy, :drop_database}} = HealProbe.run(:drop_database, %{})
  end

  test "validates params before applying anything" do
    start_supervised!({HealProbe, remedies: [Counter]})
    assert {:error, {:invalid_params, %{by: -1}}} = HealProbe.run(:bump, %{by: -1})
    assert Agent.get(Counter, & &1) == 0
  end

  test "will not start with two remedies of the same name" do
    assert {:error,
            {{:shutdown,
              {:failed_to_start_child, HealProbe.Remedies, {:duplicate_remedy, :bump}}}, _}} =
             start_supervised({HealProbe, remedies: [Counter, SameName]})
  end

  test "will not start with a module that isn't a remedy" do
    assert {:error,
            {{:shutdown,
              {:failed_to_start_child, HealProbe.Remedies, {:missing_callbacks, String, _}}}, _}} =
             start_supervised({HealProbe, remedies: [String]})
  end
end
