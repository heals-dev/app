defmodule HealProbe.QueriesTest do
  use ExUnit.Case, async: true

  alias HealProbe.Queries

  defmodule Holder do
    @moduledoc false
    use GenServer
    def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
    # State that must never leave the app.
    def init(:ok), do: {:ok, %{password: "hunter2"}}
  end

  test "lists the queries it answers" do
    assert Queries.names() == ["vm", "top_processes", "process_info", "supervision_tree"]
  end

  test "vm reports counts, limits and memory" do
    {:ok, vm} = Queries.run("vm", %{})
    assert vm["process_count"] > 0 and vm["process_count"] <= vm["process_limit"]
    assert vm["atom_count"] <= vm["atom_limit"]
    assert vm["memory"]["total"] > 0
    assert is_binary(vm["otp_release"])
  end

  test "top_processes sorts, limits and validates" do
    {:ok, %{"by" => "memory", "processes" => procs}} =
      Queries.run("top_processes", %{"limit" => 5})

    assert length(procs) == 5
    mems = Enum.map(procs, & &1["memory"])
    assert mems == Enum.sort(mems, :desc)

    {:ok, %{"by" => "message_queue_len"}} =
      Queries.run("top_processes", %{"by" => "message_queue_len", "limit" => 1.0})

    {:ok, %{"processes" => [_ | _]}} = Queries.run("top_processes", %{"by" => "reductions"})

    assert {:error, "by must be one of" <> _} = Queries.run("top_processes", %{"by" => "state"})
    assert {:error, "limit must be 1-50"} = Queries.run("top_processes", %{"limit" => 500})
  end

  test "a process with a large mailbox tops the mailbox list" do
    pid = spawn(fn -> receive do: (:never -> :ok) end)
    for i <- 1..5_000, do: send(pid, {:msg, i})

    {:ok, %{"processes" => [top | _]}} =
      Queries.run("top_processes", %{"by" => "message_queue_len", "limit" => 1})

    assert top["pid"] == inspect(pid)
    assert top["message_queue_len"] == 5_000
    Process.exit(pid, :kill)
  end

  test "process_info describes a registered process without its state" do
    name = :"heals_queries_test_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Holder, name})

    {:ok, info} = Queries.run("process_info", %{"name" => Atom.to_string(name)})
    assert info["name"] == inspect(name)
    assert info["status"] in ["waiting", "running", "runnable"]
    refute inspect(info) =~ "hunter2"

    assert Map.keys(info) |> Enum.sort() ==
             ~w(current_function links memory message_queue_len name pid reductions status)
  end

  test "unknown names are errors, and never create atoms" do
    never_seen = "heals_never_an_atom_" <> Base.encode16(:crypto.strong_rand_bytes(8))

    assert {:error, "no process registered as " <> _} =
             Queries.run("process_info", %{"name" => never_seen})

    assert {:error, "no process registered as " <> _} =
             Queries.run("process_info", %{"name" => "Elixir.Enum"})

    assert {:error, "a registered name is required"} = Queries.run("process_info", %{})
    # Checked by name: the VM-wide atom count moves with other async tests.
    assert_raise ArgumentError, fn -> String.to_existing_atom(never_seen) end
  end

  test "supervision_tree nests to the requested depth" do
    {:ok, sup} =
      Supervisor.start_link(
        [
          %{
            id: :inner,
            start:
              {Supervisor, :start_link,
               [
                 [%{id: :leaf, start: {Agent, :start_link, [fn -> 1 end]}}],
                 [strategy: :one_for_one]
               ]},
            type: :supervisor
          }
        ],
        strategy: :one_for_one,
        name: HealsQueriesTestSup
      )

    on_exit(fn -> if Process.alive?(sup), do: Process.exit(sup, :shutdown) end)

    {:ok, tree} =
      Queries.run("supervision_tree", %{
        "supervisor" => "Elixir.HealsQueriesTestSup",
        "depth" => 2
      })

    assert [
             %{
               "id" => ":inner",
               "type" => "supervisor",
               "running" => true,
               "children" => [%{"id" => ":leaf"}]
             }
           ] = tree["children"]

    {:ok, shallow} =
      Queries.run("supervision_tree", %{
        "supervisor" => "Elixir.HealsQueriesTestSup",
        "depth" => 1
      })

    refute Map.has_key?(hd(shallow["children"]), "children")

    assert {:error, "depth must be 1-4"} =
             Queries.run("supervision_tree", %{
               "supervisor" => "Elixir.HealsQueriesTestSup",
               "depth" => 9
             })
  end

  test "supervision_tree does not call a worker declared as a supervisor" do
    worker = :"heals_fake_sup_#{System.unique_integer([:positive])}"

    {:ok, sup} =
      Supervisor.start_link(
        [%{id: :fake, start: {Holder, :start_link, [worker]}, type: :supervisor}],
        strategy: :one_for_one,
        name: HealsQueriesFakeSup
      )

    on_exit(fn -> if Process.alive?(sup), do: Process.exit(sup, :shutdown) end)
    before = Process.whereis(worker)

    {:ok, tree} =
      Queries.run("supervision_tree", %{
        "supervisor" => "Elixir.HealsQueriesFakeSup",
        "depth" => 2
      })

    assert [%{"id" => ":fake", "type" => "supervisor", "running" => true} = node] =
             tree["children"]

    refute Map.has_key?(node, "children")
    # The worker got no :which_children call, so it did not crash and restart.
    assert Process.whereis(worker) == before
    assert Process.alive?(before)
  end

  test "supervision_tree is bounded in all, and says when it was cut short" do
    agent = fn id -> %{id: id, start: {Agent, :start_link, [fn -> :ok end]}} end

    inner = fn i ->
      %{
        id: {:inner, i},
        start:
          {Supervisor, :start_link,
           [Enum.map(1..100, &agent.({i, &1})), [strategy: :one_for_one]]},
        type: :supervisor
      }
    end

    # 15 supervisors of 100: 1515 children in all, past the 1000 bound.
    {:ok, sup} =
      Supervisor.start_link(Enum.map(1..15, inner),
        strategy: :one_for_one,
        name: HealsQueriesWideSup
      )

    on_exit(fn -> if Process.alive?(sup), do: Process.exit(sup, :shutdown) end)

    {:ok, tree} =
      Queries.run("supervision_tree", %{"supervisor" => "Elixir.HealsQueriesWideSup"})

    count = fn nodes, count ->
      Enum.reduce(nodes, length(nodes), &(&2 + count.(Map.get(&1, "children", []), count)))
    end

    assert count.(tree["children"], count) == 1000
    assert tree["truncated"] == true

    # Within the bounds the answer is whole, and not marked.
    {:ok, whole} =
      Queries.run("supervision_tree", %{
        "supervisor" => "Elixir.HealsQueriesWideSup",
        "depth" => 1
      })

    assert length(whole["children"]) == 15
    refute Map.has_key?(whole, "truncated")
  end

  test "supervision_tree marks a supervisor's children cut at 100, and shortens long ids" do
    long = String.duplicate("x", 10_000)
    agents = for i <- 1..101, do: %{id: {long, i}, start: {Agent, :start_link, [fn -> :ok end]}}
    {:ok, sup} = Supervisor.start_link(agents, strategy: :one_for_one, name: HealsQueriesLongSup)
    on_exit(fn -> if Process.alive?(sup), do: Process.exit(sup, :shutdown) end)

    {:ok, tree} =
      Queries.run("supervision_tree", %{"supervisor" => "Elixir.HealsQueriesLongSup"})

    assert length(tree["children"]) == 100
    assert tree["truncated"] == true
    assert Enum.all?(tree["children"], &(String.length(&1["id"]) <= 201))
  end

  test "supervision_tree cuts ids by bytes, not graphemes" do
    # 300 graphemes, each a base letter and 50 combining marks: ~30 KB.
    heavy = String.duplicate("e" <> String.duplicate("\u0301", 50), 300)
    agents = for i <- 1..3, do: %{id: {heavy, i}, start: {Agent, :start_link, [fn -> :ok end]}}
    {:ok, sup} = Supervisor.start_link(agents, strategy: :one_for_one, name: HealsQueriesHeavySup)
    on_exit(fn -> if Process.alive?(sup), do: Process.exit(sup, :shutdown) end)

    {:ok, tree} =
      Queries.run("supervision_tree", %{"supervisor" => "Elixir.HealsQueriesHeavySup"})

    assert length(tree["children"]) == 3

    for %{"id" => id} <- tree["children"] do
      assert byte_size(id) <= 200 + byte_size("…")
      assert String.valid?(id)
      assert String.ends_with?(id, "…")
    end
  end

  test "supervision_tree bounds the whole answer's size, and says when it was cut short" do
    long = String.duplicate("x", 10_000)

    inner = fn i ->
      %{
        id: {:inner, i},
        start:
          {Supervisor, :start_link,
           [
             for(j <- 1..100, do: %{id: {long, j}, start: {Agent, :start_link, [fn -> :ok end]}}),
             [strategy: :one_for_one]
           ]},
        type: :supervisor
      }
    end

    # 10 supervisors of 100 children with long ids: within the 1000 nodes,
    # but each id is cut to 200 bytes, ~270 KB in all.
    {:ok, sup} =
      Supervisor.start_link(Enum.map(1..10, inner),
        strategy: :one_for_one,
        name: HealsQueriesBigSup
      )

    on_exit(fn -> if Process.alive?(sup), do: Process.exit(sup, :shutdown) end)

    {:ok, tree} = Queries.run("supervision_tree", %{"supervisor" => "Elixir.HealsQueriesBigSup"})

    assert tree["truncated"] == true
    size = tree |> HealProtocol.JSON.to_struct() |> Protobuf.encode() |> byte_size()
    assert size <= 160 * 1024
  end

  test "supervision_tree answers a supervisor of more than 1000 children with counts, never its list" do
    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one, name: HealsQueriesHugeSup)
    on_exit(fn -> if Process.alive?(sup), do: Process.exit(sup, :shutdown) end)

    for _ <- 1..1001,
        do: {:ok, _} = DynamicSupervisor.start_child(sup, {Agent, fn -> :ok end})

    :erlang.trace(sup, true, [:receive])

    {:ok, tree} =
      Queries.run("supervision_tree", %{"supervisor" => "Elixir.HealsQueriesHugeSup"})

    :erlang.trace(sup, false, [:receive])

    assert tree["truncated"] == true
    assert tree["counts"]["specs"] == 1001
    assert tree["counts"]["active"] == 1001
    refute Map.has_key?(tree, "children")
    refute_received {:trace, ^sup, :receive, {:"$gen_call", _, :which_children}}
  end

  defmodule SimpleSup do
    @moduledoc false
    @behaviour :supervisor
    @impl true
    def init(:ok) do
      child = %{id: :agent, start: {Agent, :start_link, []}}
      {:ok, {%{strategy: :simple_one_for_one}, [child]}}
    end
  end

  test "supervision_tree answers a :simple_one_for_one supervisor of more than 1000 children with counts" do
    {:ok, sup} = :supervisor.start_link({:local, HealsQueriesSimpleSup}, SimpleSup, :ok)
    on_exit(fn -> if Process.alive?(sup), do: Process.exit(sup, :shutdown) end)

    for _ <- 1..1001, do: {:ok, _} = :supervisor.start_child(sup, [fn -> :ok end])

    :erlang.trace(sup, true, [:receive])

    {:ok, tree} =
      Queries.run("supervision_tree", %{"supervisor" => "Elixir.HealsQueriesSimpleSup"})

    :erlang.trace(sup, false, [:receive])

    assert tree["truncated"] == true
    assert tree["counts"]["specs"] == 1
    assert tree["counts"]["active"] == 1001
    refute Map.has_key?(tree, "children")
    refute_received {:trace, ^sup, :receive, {:"$gen_call", _, :which_children}}
  end

  test "supervision_tree refuses a process that isn't a supervisor" do
    name = :"heals_not_sup_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Holder, name})

    assert {:error, "not a supervisor: " <> _} =
             Queries.run("supervision_tree", %{"supervisor" => Atom.to_string(name)})
  end

  test "an unknown query is an error" do
    assert {:error, "unknown query: get_state"} = Queries.run("get_state", %{})
  end
end
