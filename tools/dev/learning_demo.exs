# Run by tools/dev/learning-demo.sh (inside patients/patient_zero, for its
# heal_probe and the pinned healer key), as a named node next to the healer.
#
# A demo patient, learning_demo, with one remedy (reset_cache). Its price cache
# goes stale: the probe reports crashes until the cache is reset. No runbook
# treats it, so:
#   1. an operator (alice) proposes reset_cache and bob approves it (nobody
#      approves their own proposal); it is kept;
#   2. heals records a runbook candidate; bob promotes it (assist);
#   3. the cache goes stale again: the learned runbook proposes the treatment,
#      and it waits for approval although the gate alone would allow it;
#   4. the Scribe's report and similar incidents.
#
# DEV ONLY: it drives the healer over distributed Erlang with the dev cookie.

:logger.set_handler_config(:default, :level, :warning)

defmodule LearningDemo do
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
end

defmodule LearningDemo.Cache do
  use Agent
  def start_link(_), do: Agent.start_link(fn -> :fresh end, name: __MODULE__)
  def state, do: Agent.get(__MODULE__, & &1)
  def set(s), do: Agent.update(__MODULE__, fn _ -> s end)
end

defmodule LearningDemo.ResetCache do
  @behaviour HealCore.Remedy

  @impl true
  def describe,
    do: %{
      name: :reset_cache,
      domain: :app,
      level: 2,
      reversibility: :reversible,
      blast_radius: :process,
      description: "Reset the price cache."
    }

  @impl true
  def validate(%{}), do: {:ok, %{}}

  @impl true
  def apply(_) do
    previous = LearningDemo.Cache.state()
    LearningDemo.Cache.set(:fresh)
    {:ok, previous}
  end

  @impl true
  def rollback(previous), do: LearningDemo.Cache.set(previous)
end


healer = :"heals_healer@127.0.0.1"
true = Node.connect(healer) || raise "no healer node #{healer}: start it with tools/dev/learning-demo.sh"
rpc = fn m, f, a -> :erpc.call(healer, m, f, a, 30_000) end

# Shorter windows on the dev healer, so the demo takes a minute.
tune = fn key, kv ->
  rpc.(Application, :put_env, [:healer, key, Keyword.merge(rpc.(Application, :fetch_env!, [:healer, key]), kv)])
end

tune.(:healing, settle_ms: 3_000, grace_ms: 500)
tune.(:triage, quiet_after_ms: 4_000)

patient = "learning_demo"
{:ok, _} = Application.ensure_all_started(:heal_probe)
{:ok, _} = LearningDemo.Cache.start_link([])

{:ok, _} =
  Supervisor.start_link(
    [
      {HealProbe,
       patient: patient,
       healer: "127.0.0.1:7443",
       insecure_loopback: true,
       healer_keys: Application.get_env(:patient_zero, :healer_keys) |> Enum.filter(&File.exists?/1),
       remedies: [LearningDemo.ResetCache],
       flush_ms: 100}
    ],
    strategy: :one_for_one
  )

LearningDemo.wait(fn -> HealProbe.Link.status().status == :ready end, "the probe link")
LearningDemo.say("probe linked: #{patient}, remedy reset_cache (level 2, reversible)")

# While the cache is stale, the app reports a crash every 300 ms.
crashes = fn ->
  Stream.repeatedly(fn ->
    if LearningDemo.Cache.state() == :stale do
      {:ok, s} =
        HealCore.Signal.new(%{
          patient: patient,
          kind: :crash,
          source: "cache/prices",
          subject: "stale entries",
          severity: :error
        })

      HealProbe.Collector.push(s)
    end

    Process.sleep(300)
  end)
  |> Stream.run()
end

spawn_link(crashes)

open_incident = fn ->
  rpc.(Healer.Incidents, :for_patient, [patient]) |> Enum.find(&(&1.status == "open"))
end

treatment_in = fn incident_id, states ->
  LearningDemo.wait(
    fn ->
      rpc.(Healer.Healing, :treatments, [patient])
      |> Enum.find(&(&1.incident_id == incident_id and &1.state in states))
    end,
    "a treatment in #{inspect(states)}"
  )
end

closed = fn id -> LearningDemo.wait(fn -> rpc.(Healer.Incidents, :get, [id]).status == "closed" end, "incident #{id} to close") end
cli = fn args -> {:ok, text} = rpc.(Healer.Learning.CLI, :run, [args]); text end

LearningDemo.say("== 1. the price cache goes stale; no runbook treats it")
LearningDemo.Cache.set(:stale)
first = LearningDemo.wait(open_incident, "an incident")
LearningDemo.say("incident #{first.id} open: #{first.kind} #{first.source} #{inspect(first.subject)}")
Process.sleep(2_000)
LearningDemo.say("treatments proposed by heals: #{length(rpc.(Healer.Healing, :treatments, [patient]))}")

for {who, name} <- [{"alice", "Alice"}, {"bob", "Bob"}] do
  {:ok, _} =
    rpc.(Healer.Approvals.Approvers, :save, [who, [by: "demo", name: name, roles: ["#{patient}=approve"]]])
end

LearningDemo.say("== 2. alice proposes reset_cache; bob approves it")
{:ok, t} = rpc.(Healer.Healing, :propose, [first.id, [%{remedy: "reset_cache", params: %{}}], [by: "alice"]])
LearningDemo.say("proposed #{t.id}: decision #{t.decision} (#{t.reason})")
:ok = rpc.(Healer.Healing, :approve, [t.id, [by: "bob"]])
t = treatment_in.(first.id, ["kept", "rolled_back", "rollback_failed", "interrupted"])
LearningDemo.say("treatment #{t.id}: #{t.state}")

LearningDemo.say("== 3. heals records a runbook candidate; bob promotes it")
rpc.(Healer.Learning.Server, :sync, [])
[c | _] = rpc.(Healer.Learning, :candidates, [])
IO.puts(cli.(["candidates"]))
IO.puts(cli.(["promote", c.id, "--by", "bob"]))

closed.(first.id)
LearningDemo.say("incident #{first.id} closed (quiet); the Scribe wrote its report")

LearningDemo.say("== 4. the cache goes stale again: the learned runbook proposes, and waits for approval")
LearningDemo.Cache.set(:stale)
second = LearningDemo.wait(fn -> (i = open_incident.()) && i.id != first.id && i end, "a second incident")
t2 = treatment_in.(second.id, ["awaiting_approval", "approved", "kept", "denied", "suggested"])
LearningDemo.say("incident #{second.id}: runbook #{t2.runbook}")
LearningDemo.say("decision #{t2.decision} (#{t2.reason})")
LearningDemo.say("advice: #{t2.advice}")
:ok = rpc.(Healer.Healing, :approve, [t2.id, [by: "alice"]])
t2 = treatment_in.(second.id, ["kept", "rolled_back", "rollback_failed", "interrupted"])
LearningDemo.say("treatment #{t2.id}: #{t2.state}")
closed.(second.id)
rpc.(Healer.Learning.Server, :sync, [])
LearningDemo.say("incident #{second.id} closed")

File.write!(System.fetch_env!("LEARNING_DEMO_OUT"), second.id)
