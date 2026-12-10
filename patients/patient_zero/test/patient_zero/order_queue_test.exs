defmodule PatientZero.OrderQueueTest do
  # Each test runs its own queue, so these don't touch the app's.
  use ExUnit.Case, async: true

  alias PatientZero.OrderQueue, as: Q

  setup do
    name = :"queue_#{System.unique_integer([:positive])}"
    start_supervised!({Q, name: name})
    %{q: name}
  end

  defp order(id, poison \\ false), do: %{id: id, amount: 10, poison: poison}

  test "is first in, first out, and peek doesn't remove", %{q: q} do
    assert Q.peek(q) == :empty
    :ok = Q.push(q, order("a"))
    :ok = Q.push(q, order("b"))

    assert {:ok, %{id: "a"}} = Q.peek(q)
    assert {:ok, %{id: "a"}} = Q.peek(q)
    assert Q.depth(q) == 2
  end

  test "ack removes the head only when the id matches", %{q: q} do
    :ok = Q.push(q, order("a"))
    :ok = Q.push(q, order("b"))

    assert {:error, :not_head} = Q.ack(q, "b")
    assert Q.depth(q) == 2
    assert :ok = Q.ack(q, "a")
    assert {:ok, %{id: "b"}} = Q.peek(q)
  end

  test "ack on an empty queue is refused", %{q: q} do
    assert {:error, :not_head} = Q.ack(q, "a")
  end

  test "quarantine moves the head to the dead letters, oldest first", %{q: q} do
    assert {:error, :empty} = Q.quarantine_head(q)

    for id <- ~w(a b c), do: Q.push(q, order(id))
    assert {:ok, %{id: "a"}} = Q.quarantine_head(q)
    assert {:ok, %{id: "b"}} = Q.quarantine_head(q)

    assert Enum.map(Q.dead_letters(q), & &1.id) == ["a", "b"]
    assert {:ok, %{id: "c"}} = Q.peek(q)
  end

  test "restore puts a quarantined order back at the head", %{q: q} do
    Q.push(q, order("a"))
    Q.push(q, order("b"))
    {:ok, a} = Q.quarantine_head(q)

    assert :ok = Q.restore(q, a)
    assert {:ok, ^a} = Q.peek(q)
    assert Q.dead_letters(q) == []
  end

  test "restore refuses an order that was never quarantined", %{q: q} do
    assert {:error, :not_quarantined} = Q.restore(q, order("ghost"))
    assert Q.depth(q) == 0
  end

  test "remove_poison drops only poison orders and keeps the order of the rest", %{q: q} do
    for {id, poison} <- [{"a", false}, {"p1", true}, {"b", false}, {"p2", true}],
        do: Q.push(q, order(id, poison))

    assert Q.poisoned?(q)
    assert Q.remove_poison(q) == 2
    refute Q.poisoned?(q)
    assert Q.depth(q) == 2
    assert {:ok, %{id: "a"}} = Q.peek(q)
  end
end
