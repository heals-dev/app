# Run by tools/dev/oidc-demo.sh (inside patients/patient_zero, for its
# heal_probe and the pinned healer key), as a named node next to the healer.
#
# A demo patient, oidc_demo, with one level 3 reversible remedy that needs
# one approver; bob approves it with the role his provider group gives him. Every answer goes through the heals CLI, signed in with OIDC
# (the session files `heals login` saved), never IEx.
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

  # The heals CLI as `who` runs it: with their session file from heals login.
  def heals(who, args, quiet \\ false) do
    env = [
      {"HEALS_URL", System.fetch_env!("HEALS_URL")},
      {"HEALS_CA", System.fetch_env!("HEALS_CA")},
      {"HEALS_LOGIN_FILE", Path.join(System.fetch_env!("DEMO_SESSIONS"), "#{who}.json")}
    ]

    {out, code} =
      System.cmd(System.fetch_env!("HEALS_CLI"), args, env: env, stderr_to_stdout: true)

    unless quiet do
      IO.puts("\n#{who}$ heals #{Enum.map_join(args, " ", &if(&1 =~ " ", do: inspect(&1), else: &1))}")
      IO.puts(String.trim_trailing(out) |> String.replace(~r/^/m, "  "))
      IO.puts("")
    end

    {out, code}
  end
end

defmodule Demo.Faults do
  use Agent
  def start_link(_), do: Agent.start_link(fn -> :ok end, name: __MODULE__)
  def get, do: Agent.get(__MODULE__, & &1)
  def set(v), do: Agent.update(__MODULE__, fn _ -> v end)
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
  def apply(_), do: {:ok, Demo.Faults.get() |> tap(fn _ -> Demo.Faults.set(:ok) end)}
  @impl true
  def rollback(previous), do: Demo.Faults.set(previous)
end

healer = :"heals_healer@127.0.0.1"
true = Node.connect(healer) || raise "no healer node #{healer}: start it with tools/dev/oidc-demo.sh"
rpc = fn m, f, a -> :erpc.call(healer, m, f, a, 30_000) end

healing = rpc.(Application, :fetch_env!, [:healer, :healing])
rpc.(Application, :put_env, [:healer, :healing, Keyword.merge(healing, settle_ms: 3_000, grace_ms: 500)])
patient = "oidc_demo"

rpc.(Application, :put_env, [
  :healer,
  :runbooks,
  [
    %{
      name: "oidc_demo/db_failover",
      patient: patient,
      kind: "crash",
      source: "db/primary",
      reason: "The primary database is down: fail over to the replica.",
      steps: [%{remedy: "failover_db", params: %{}}]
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
       remedies: [Demo.FailoverDb],
       flush_ms: 100}
    ],
    strategy: :one_for_one
  )

Demo.wait(fn -> HealProbe.Link.status().status == :ready end, "the probe link")
Demo.say("probe linked: #{patient}, remedy failover_db (L3, reversible)")

spawn_link(fn ->
  Stream.repeatedly(fn ->
    if Demo.Faults.get() != :ok do
      {:ok, s} =
        HealCore.Signal.new(%{patient: patient, kind: :crash, source: "db/primary", severity: :error})

      HealProbe.Collector.push(s)
    end

    Process.sleep(300)
  end)
  |> Stream.run()
end)

Demo.say("== the primary database fails: a level 3 reversible treatment waits for one approver")
Demo.Faults.set(:down)

t =
  Demo.wait(
    fn ->
      rpc.(Healer.Healing, :treatments, [patient])
      |> Enum.find(&(&1.runbook == "oidc_demo/db_failover" and &1.state == "awaiting_approval"))
    end,
    "the treatment to wait for approval"
  )

Demo.say("treatment #{t.id}: #{t.state} (#{t.reason})")

Demo.say("mallory signed in at the provider too, but she is no approver")
Demo.heals("mallory", ["whoami"])

Demo.say("alice: linked by her subject at the provider")
Demo.heals("alice", ["whoami"])

Demo.say("bob: mapped by his verified email; stored role *=deny, the group oncall adds oidc_demo=approve")
Demo.heals("bob", ["whoami"])
Demo.heals("bob", ["approvals"])
{out, 0} = Demo.heals("bob", ["approvals", "--json"], true)
[r] = JSON.decode!(out)["approvals"] |> Enum.filter(&(&1["treatment_id"] == t.id))
Demo.heals("bob", ["approve", r["id"], "--reason", "replica is healthy, failing over"])

final = ~w(kept rolled_back rollback_failed interrupted)

t =
  Demo.wait(
    fn ->
      rpc.(Healer.Healing, :treatments, [patient]) |> Enum.find(&(&1.id == t.id and &1.state in final))
    end,
    "the treatment to finish"
  )

Demo.say("treatment #{t.id}: #{t.state}; database #{Demo.Faults.get()}")

[entry] =
  rpc.(Healer.Healing.IntentLog, :for_treatment, [t.id]) |> Enum.filter(&(&1.event == "approval"))

Demo.say("intent log `approval`: by #{entry.data["by"]}, channel #{entry.data["channel"]}, auth #{JSON.encode!(entry.data["auth"])}")
Demo.say("intent log verifies: #{inspect(rpc.(Healer.Healing.IntentLog, :verify, []))}")
