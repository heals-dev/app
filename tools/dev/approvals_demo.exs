# Run by tools/dev/approvals-demo.sh (inside patients/patient_zero, for its
# heal_probe and the pinned healer key), as a named node next to the healer.
#
# A demo patient, approvals_demo, with two level 3 remedies:
#   failover_db  reversible    one approver
#   purge_queue  forward-only  two distinct approvers
# Its runbooks propose them when the database or the queue fails. Every
# answer goes through the heals CLI (or the webhook receiver), never IEx.
#
# DEV ONLY: it sets runbooks on the healer over distributed Erlang.

:logger.set_handler_config(:default, :level, :warning)

defmodule Demo do
  def say(text), do: IO.puts("#{Time.utc_now() |> Time.truncate(:second)}  #{text}")

  def wait(fun, what, tries \\ 300) do
    case fun.() do
      falsy when falsy in [nil, false] ->
        if tries == 0, do: raise("timed out waiting for #{what}")
        Process.sleep(200)
        wait(fun, what, tries - 1)

      value ->
        value
    end
  end

  # The heals CLI as an operator runs it: as `who`, with their token file.
  def heals(who, args) do
    env = [
      {"HEALS_URL", System.fetch_env!("HEALS_URL")},
      {"HEALS_CA", System.fetch_env!("HEALS_CA")},
      {"HEALS_TOKEN_FILE", Path.join(System.fetch_env!("DEMO_TOKENS"), "#{who}.token")}
    ]

    {out, code} = System.cmd(System.fetch_env!("HEALS_CLI"), args, env: env, stderr_to_stdout: true)
    IO.puts("\n#{who}$ heals #{Enum.join(Enum.map(args, &shell_arg/1), " ")}")
    IO.puts(String.trim_trailing(out) |> String.replace(~r/^/m, "  "))
    IO.puts("")
    {out, code}
  end

  defp shell_arg(arg), do: if(String.contains?(arg, " "), do: inspect(arg), else: arg)

  def pending(who) do
    {out, 0} = heals_quiet(who, ["approvals", "--json"])
    JSON.decode!(out)["approvals"]
  end

  def heals_quiet(who, args) do
    env = [
      {"HEALS_URL", System.fetch_env!("HEALS_URL")},
      {"HEALS_CA", System.fetch_env!("HEALS_CA")},
      {"HEALS_TOKEN_FILE", Path.join(System.fetch_env!("DEMO_TOKENS"), "#{who}.token")}
    ]

    System.cmd(System.fetch_env!("HEALS_CLI"), args, env: env)
  end
end

defmodule Demo.Faults do
  use Agent
  def start_link(_), do: Agent.start_link(fn -> %{db: :ok, queue: :ok} end, name: __MODULE__)
  def get(k), do: Agent.get(__MODULE__, & &1[k])
  def set(k, v), do: Agent.update(__MODULE__, &Map.put(&1, k, v))
end

defmodule Demo.FailoverDb do
  @behaviour HealCore.Remedy
  @impl true
  def describe,
    do: %{
      name: :failover_db,
      domain: :infra,
      level: 3,
      reversibility: :reversible,
      blast_radius: :application,
      description: "Fail the database over to its replica."
    }

  @impl true
  def validate(%{}), do: {:ok, %{}}
  @impl true
  def apply(_), do: {:ok, Demo.Faults.get(:db) |> tap(fn _ -> Demo.Faults.set(:db, :ok) end)}
  @impl true
  def rollback(previous), do: Demo.Faults.set(:db, previous)
end

defmodule Demo.PurgeQueue do
  @behaviour HealCore.Remedy
  @impl true
  def describe,
    do: %{
      name: :purge_queue,
      domain: :app,
      level: 3,
      reversibility: :forward_only,
      blast_radius: :application,
      description: "Drop every message in the orders queue."
    }

  @impl true
  def validate(%{}), do: {:ok, %{}}
  @impl true
  def apply(_), do: {:ok, Demo.Faults.set(:queue, :ok)}
  @impl true
  def rollback(_), do: {:error, :forward_only}
end

healer = :"heals_healer@127.0.0.1"
true = Node.connect(healer) || raise "no healer node #{healer}: start it with tools/dev/approvals-demo.sh"
rpc = fn m, f, a -> :erpc.call(healer, m, f, a, 30_000) end

tune = fn key, kv ->
  rpc.(Application, :put_env, [:healer, key, Keyword.merge(rpc.(Application, :fetch_env!, [:healer, key]), kv)])
end

tune.(:healing, settle_ms: 3_000, grace_ms: 500)
patient = "approvals_demo"

rpc.(Application, :put_env, [
  :healer,
  :runbooks,
  [
    %{
      name: "approvals_demo/db_failover",
      patient: patient,
      kind: "crash",
      source: "db/primary",
      reason: "The primary database is down: fail over to the replica.",
      steps: [%{remedy: "failover_db", params: %{}}]
    },
    %{
      name: "approvals_demo/queue_purge",
      patient: patient,
      kind: "crash",
      source: "queue/orders",
      reason: "The orders queue is poisoned: purge it.",
      steps: [%{remedy: "purge_queue", params: %{}}]
    }
  ]
])

{:ok, _} = Application.ensure_all_started(:heal_probe)
{:ok, _} = Demo.Faults.start_link([])

{:ok, _} =
  Supervisor.start_link(
    [
      {HealProbe,
       patient: patient,
       healer: "127.0.0.1:7443",
       insecure_loopback: true,
       healer_keys: Application.get_env(:patient_zero, :healer_keys) |> Enum.filter(&File.exists?/1),
       remedies: [Demo.FailoverDb, Demo.PurgeQueue],
       flush_ms: 100}
    ],
    strategy: :one_for_one
  )

Demo.wait(fn -> HealProbe.Link.status().status == :ready end, "the probe link")
Demo.say("probe linked: #{patient}, remedies failover_db (L3, reversible), purge_queue (L3, forward-only)")

# While a part is down, the app reports a crash for it every 300 ms.
spawn_link(fn ->
  Stream.repeatedly(fn ->
    for {part, source} <- [db: "db/primary", queue: "queue/orders"], Demo.Faults.get(part) != :ok do
      {:ok, s} =
        HealCore.Signal.new(%{patient: patient, kind: :crash, source: source, severity: :error})

      HealProbe.Collector.push(s)
    end

    Process.sleep(300)
  end)
  |> Stream.run()
end)

treatment = fn runbook, states ->
  Demo.wait(
    fn ->
      rpc.(Healer.Healing, :treatments, [patient])
      |> Enum.find(&(&1.runbook == runbook and &1.state in states))
    end,
    "#{runbook} in #{inspect(states)}"
  )
end

final = ~w(kept rolled_back rollback_failed interrupted)

Demo.say("== 1. the primary database fails: a level 3 reversible treatment waits for one approver")
Demo.Faults.set(:db, :down)
t1 = treatment.("approvals_demo/db_failover", ["awaiting_approval"])
Demo.say("treatment #{t1.id}: #{t1.state} (#{t1.reason})")
Demo.heals("alice", ["approvals"])
[r1] = Enum.filter(Demo.pending("alice"), &(&1["treatment_id"] == t1.id))
Demo.heals("alice", ["approve", r1["id"], "--reason", "replica is healthy, failing over"])
t1 = treatment.("approvals_demo/db_failover", final)
Demo.say("treatment #{t1.id}: #{t1.state}; database #{Demo.Faults.get(:db)}")

Demo.say("== 2. the orders queue is poisoned: a forward-only treatment needs two distinct approvers")
Demo.Faults.set(:queue, :stuck)
t2 = treatment.("approvals_demo/queue_purge", ["awaiting_approval"])
Demo.say("treatment #{t2.id}: #{t2.state} (#{t2.reason})")
Demo.say("the webhook receiver gets the signed request and relays carol's approval")

r2 =
  Demo.wait(
    fn ->
      Enum.find(Demo.pending("alice"), &(&1["treatment_id"] == t2.id and &1["remaining"] == 1))
    end,
    "carol's relayed approval"
  )

Demo.heals("alice", ["show", r2["id"]])
Demo.say("bob may only deny; he tries to approve")
Demo.heals("bob", ["approve", r2["id"]])
Demo.heals("alice", ["approve", r2["id"], "--reason", "poison message confirmed"])
t2 = treatment.("approvals_demo/queue_purge", final)
Demo.say("treatment #{t2.id}: #{t2.state}; queue #{Demo.Faults.get(:queue)}")

events =
  rpc.(Healer.Healing.IntentLog, :for_treatment, [t2.id])
  |> Enum.map_join(" ", & &1.event)

Demo.say("intent log for #{t2.id}: #{events}")
Demo.say("intent log verifies: #{inspect(rpc.(Healer.Healing.IntentLog, :verify, []))}")
