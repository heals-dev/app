defmodule HealProbe.RemediesIsolationTest do
  use ExUnit.Case, async: false

  # Remedies that misbehave in the ways a real one might.
  defmodule Failing do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe, do: desc(:failing)
    def validate(p), do: {:ok, p}
    def apply(_), do: {:error, :target_busy}
    def rollback(_), do: {:error, :nothing_to_undo}

    def desc(name),
      do: %{
        name: name,
        domain: :ops,
        level: 1,
        reversibility: :reversible,
        blast_radius: :process,
        description: "x"
      }
  end

  defmodule Raising do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe, do: Failing.desc(:raising)
    def validate(p), do: {:ok, p}
    def apply(_), do: raise("boom")
    def rollback(_), do: :ok
  end

  defmodule Slow do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe, do: Failing.desc(:slow)
    def validate(p), do: {:ok, p}

    def apply(%{notify: pid}) do
      send(pid, {:slow_started, self()})
      receive do: (:go -> {:ok, :done})
    end

    def rollback(_), do: :ok
  end

  defmodule Echo do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe, do: Failing.desc(:echo)
    def validate(params), do: {:ok, Map.put(params, :validated, true)}
    def apply(params), do: {:ok, params}
    def rollback(_), do: :ok
  end

  test "with no remedies the allow-list is empty and everything is refused" do
    start_supervised!(HealProbe)
    assert HealProbe.remedies() == []
    assert {:error, {:unknown_remedy, :restart_child}} = HealProbe.run(:restart_child)
  end

  test "lists remedies sorted by name" do
    start_supervised!({HealProbe, remedies: [Slow, Echo, Failing, Raising]})
    assert Enum.map(HealProbe.remedies(), & &1.name) == [:echo, :failing, :raising, :slow]
  end

  test "apply gets the params as validate returned them, and defaults to an empty map" do
    start_supervised!({HealProbe, remedies: [Echo]})
    assert {:ok, {:echo, %{validated: true}}} = HealProbe.run(:echo)
    assert {:ok, {:echo, %{validated: true}}} = HealProbe.Remedies.run(:echo)
    assert {:ok, {:echo, %{a: 1, validated: true}}} = HealProbe.run(:echo, %{a: 1})
  end

  test "errors from apply and rollback come back unchanged" do
    start_supervised!({HealProbe, remedies: [Failing]})
    assert {:error, :target_busy} = HealProbe.run(:failing)
    assert {:error, :nothing_to_undo} = HealProbe.rollback({:failing, :token})
  end

  test "a token for a remedy that isn't registered is refused" do
    start_supervised!({HealProbe, remedies: [Echo]})
    assert {:error, {:unknown_remedy, :failing}} = HealProbe.rollback({:failing, :token})
  end

  test "a remedy that raises crashes its caller, not the allow-list" do
    start_supervised!({HealProbe, remedies: [Raising, Echo]})
    registry = Process.whereis(HealProbe.Remedies)

    assert_raise RuntimeError, "boom", fn -> HealProbe.run(:raising) end

    assert Process.whereis(HealProbe.Remedies) == registry
    assert {:ok, _} = HealProbe.run(:echo)
  end

  test "a slow remedy doesn't block the allow-list" do
    start_supervised!({HealProbe, remedies: [Slow, Echo]})
    test = self()

    task = Task.async(fn -> HealProbe.run(:slow, %{notify: test}) end)
    assert_receive {:slow_started, runner}

    # While the slow remedy is still running, the allow-list still answers.
    assert length(HealProbe.remedies()) == 2
    assert {:ok, _} = HealProbe.run(:echo)

    send(runner, :go)
    assert {:ok, {:slow, :done}} = Task.await(task)
  end

  test "the allow-list can't be changed after start" do
    start_supervised!({HealProbe, remedies: [Echo]})
    exported = HealProbe.Remedies.__info__(:functions)
    refute Enum.any?(exported, fn {name, _} -> name in [:register, :add, :put, :delete] end)
  end
end
