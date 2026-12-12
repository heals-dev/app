defmodule HealProbe.Queries do
  @moduledoc """
  Read-only questions the healer may ask a running app (`Query` in
  `heals-dev/docs: 14-protocol.md`). Agents use them to diagnose.

  | Query | Args | Answers |
  |-------|------|---------|
  | `vm` | none | OTP release, uptime, process/port/atom counts and limits, memory |
  | `top_processes` | `by`: `memory`, `message_queue_len` or `reductions`; `limit` 1-50 (10) | the top processes |
  | `process_info` | `name`: a registered name | facts about that process |
  | `supervision_tree` | `supervisor`: a registered name; `depth` 1-4 (2) | its children, nested (at most 100 per supervisor, and 1000 or about 128 KiB of ids in all; ids cut to 200 bytes; `truncated` when cut short). A supervisor with more than 1000 children is answered with its counts only (`counts`, and `truncated`): its children are never listed |

  Never returned: process state, messages or the process dictionary, which
  can hold secrets. Names from the healer are looked up as **existing** atoms
  only, so a query can't create atoms. Results are size-limited.
  """

  @names ["vm", "top_processes", "process_info", "supervision_tree"]
  @max_children 100
  # A supervision_tree answer holds at most @max_nodes children in all, each
  # id inspected and cut to at most @max_id_bytes bytes (bytes, not
  # graphemes: one grapheme can hold any number of combining marks), and at
  # most @max_tree_bytes of ids and node overhead in all, so one query stays
  # well under the healer's message limit (1,310,720 bytes) however wide and
  # deep the tree is. An answer that leaves children out (past @max_children
  # under one supervisor, past @max_nodes or @max_tree_bytes in all) says so
  # with "truncated" => true; a shortened id ends in "…".
  @max_nodes 1_000
  @max_id_bytes 200
  @max_tree_bytes 128 * 1024
  # What a node costs besides its id, counted generously: its keys, type,
  # running flag and the encoding around them.
  @node_bytes 64
  # A supervisor's children are listed only when it has at most this many:
  # which_children makes the supervisor build and copy its whole list, so
  # past this only its counts are read (Supervisor.count_children/1, which
  # copies nothing).
  @max_listed 1_000

  @doc "The queries this probe answers (sent in Hello)."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "Runs a query. Results are JSON-like maps."
  @spec run(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def run("vm", _args), do: {:ok, vm()}
  def run("top_processes", args), do: top_processes(args)

  def run("process_info", args),
    do: with({:ok, pid} <- registered(args["name"]), do: describe(pid, args["name"]))

  def run("supervision_tree", args), do: supervision_tree(args)
  def run(name, _args), do: {:error, "unknown query: " <> to_string(name)}

  defp vm do
    mem = :erlang.memory()

    %{
      "otp_release" => to_string(:erlang.system_info(:otp_release)),
      "uptime_ms" => :erlang.statistics(:wall_clock) |> elem(0),
      "process_count" => :erlang.system_info(:process_count),
      "process_limit" => :erlang.system_info(:process_limit),
      "port_count" => :erlang.system_info(:port_count),
      "atom_count" => :erlang.system_info(:atom_count),
      "atom_limit" => :erlang.system_info(:atom_limit),
      "schedulers_online" => :erlang.system_info(:schedulers_online),
      "memory" =>
        Map.new(Keyword.take(mem, [:total, :processes, :ets, :binary, :atom, :code]), fn {k, v} ->
          {Atom.to_string(k), v}
        end)
    }
  end

  @sort_keys %{
    "memory" => :memory,
    "message_queue_len" => :message_queue_len,
    "reductions" => :reductions
  }

  defp top_processes(args) do
    with {:ok, key} <- fetch_choice(@sort_keys, Map.get(args, "by", "memory"), "by"),
         {:ok, limit} <- bounded(Map.get(args, "limit", 10), 1, 50, "limit") do
      top =
        Process.list()
        |> Enum.flat_map(&sample(&1, key))
        |> Enum.sort_by(&elem(&1, 1), :desc)
        # Described in rank order; a process that ended since it was ranked is
        # skipped and the next one fills its place.
        |> Stream.flat_map(fn {pid, value} ->
          # Report the value that was ranked, so order and numbers agree.
          pid |> facts() |> List.wrap() |> Enum.map(&Map.put(&1, Atom.to_string(key), value))
        end)
        |> Enum.take(limit)

      {:ok, %{"by" => Atom.to_string(key), "processes" => top}}
    end
  end

  # A process may end between listing and reading it.
  defp sample(pid, key) do
    case Process.info(pid, [key]) do
      [{^key, value}] -> [{pid, value}]
      nil -> []
    end
  end

  defp describe(pid, name) do
    case facts(pid) do
      nil -> {:error, "process ended: " <> name}
      f -> {:ok, f}
    end
  end

  # Only counters and names: no state, messages or dictionary.
  defp facts(pid) do
    case Process.info(pid, [
           :registered_name,
           :current_function,
           :memory,
           :message_queue_len,
           :reductions,
           :status,
           :links
         ]) do
      nil ->
        nil

      info ->
        %{
          "pid" => inspect(pid),
          "name" => process_name(pid, info[:registered_name]),
          "current_function" => mfa(info[:current_function]),
          "memory" => info[:memory],
          "message_queue_len" => info[:message_queue_len],
          "reductions" => info[:reductions],
          "status" => Atom.to_string(info[:status]),
          "links" => length(info[:links])
        }
    end
  end

  defp process_name(_pid, name) when is_atom(name) and name not in [nil, []], do: inspect(name)

  defp process_name(pid, _) do
    case :proc_lib.translate_initial_call(pid) do
      {m, f, a} -> mfa({m, f, a})
      _ -> "unnamed"
    end
  end

  defp mfa({m, f, a}) when is_integer(a), do: "#{inspect(m)}.#{f}/#{a}"
  defp mfa(_), do: nil

  defp supervision_tree(args) do
    with {:ok, pid} <- registered(args["supervisor"]),
         {:ok, depth} <- bounded(Map.get(args, "depth", 2), 1, 4, "depth"),
         true <- supervisor?(pid) || {:error, "not a supervisor: " <> args["supervisor"]} do
      {listing, {_left, _bytes, cut?}} = listing(pid, depth, {@max_nodes, @max_tree_bytes, false})
      tree = Map.put(listing, "supervisor", args["supervisor"])
      {:ok, if(cut?, do: Map.put(tree, "truncated", true), else: tree)}
    end
  end

  # A supervisor's children (%{"children" => ...}), or only their counts
  # (%{"counts" => ...}) when it has more than @max_listed, which sets cut?.
  # A :simple_one_for_one supervisor counts one spec whatever its number of
  # children, so the largest of the counts is the one compared.
  defp listing(pid, depth, {left, bytes, _cut?} = budget) do
    counts = count_children(pid)

    if many?(counts) do
      counts = Map.new(counts, fn {k, v} -> {Atom.to_string(k), v} end)
      {%{"counts" => counts}, {left, bytes, true}}
    else
      {children, budget} = children(pid, depth, budget)
      {%{"children" => children}, budget}
    end
  end

  defp many?(%{specs: specs, active: active, supervisors: sups, workers: workers}),
    do: Enum.max([specs, active, sups + workers]) > @max_listed

  defp many?(_counts), do: false

  # Walks the tree depth first with {nodes left, bytes left, cut?}: every
  # child described spends one of the @max_nodes and its size of the
  # @max_tree_bytes, and cut? is set once a bound left any out.
  defp children(pid, depth, {left, bytes, cut?}) do
    {listed, rest} = pid |> which_children() |> Enum.split(@max_children)

    {nodes, budget} =
      Enum.reduce_while(listed, {[], {left, bytes, cut? or rest != []}}, fn
        child, {acc, {left, bytes, cut?}} ->
          id = short_id(elem(child, 0))
          cost = byte_size(id) + @node_bytes

          if left == 0 or cost > bytes do
            {:halt, {acc, {left, bytes, true}}}
          else
            {node, budget} = child_node(child, id, depth, {left - 1, bytes - cost, cut?})
            {:cont, {[node | acc], budget}}
          end
      end)

    {Enum.reverse(nodes), budget}
  end

  defp child_node({_id, child, type, _modules}, id, depth, budget) do
    node = %{"id" => id, "type" => Atom.to_string(type), "running" => is_pid(child)}

    # Only a real supervisor answers :which_children; a worker declared
    # with type :supervisor would crash on it (as in RestartChild).
    if type == :supervisor and is_pid(child) and depth > 1 and supervisor?(child) do
      {listing, budget} = listing(child, depth - 1, budget)
      {Map.merge(node, listing), budget}
    else
      {node, budget}
    end
  end

  defp count_children(pid) do
    Supervisor.count_children(pid)
  catch
    :exit, _ -> nil
  end

  defp which_children(pid) do
    Supervisor.which_children(pid)
  catch
    :exit, _ -> []
  end

  defp short_id(id) do
    text = inspect(id, limit: 20, printable_limit: @max_id_bytes)
    short = HealProbe.Clean.text(text, @max_id_bytes)
    if byte_size(short) < byte_size(text), do: short <> "…", else: short
  end

  defp supervisor?(pid), do: match?({:supervisor, _, _}, :proc_lib.initial_call(pid))

  # Existing atoms only: a remote name must never create one.
  defp registered(name) when is_binary(name) and name != "" do
    atom = String.to_existing_atom(name)

    case Process.whereis(atom) do
      nil -> {:error, "no process registered as " <> name}
      pid -> {:ok, pid}
    end
  rescue
    ArgumentError -> {:error, "no process registered as " <> name}
  end

  defp registered(_), do: {:error, "a registered name is required"}

  defp fetch_choice(map, value, field) do
    case Map.fetch(map, value) do
      {:ok, v} -> {:ok, v}
      :error -> {:error, "#{field} must be one of #{Enum.join(Map.keys(map), ", ")}"}
    end
  end

  defp bounded(n, lo, hi, _field) when is_number(n) and n >= lo and n <= hi, do: {:ok, trunc(n)}
  defp bounded(_n, lo, hi, field), do: {:error, "#{field} must be #{lo}-#{hi}"}
end
