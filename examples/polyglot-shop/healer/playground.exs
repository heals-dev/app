# The healer for the polyglot playground. tools/dev/playground.sh runs it in
# apps/healer as `mix run --no-start <this file>`: the config (config.exs,
# runtime.exs and the environment the script sets) is loaded, then this file
# swaps in the shop's runbooks, starts the healer, and logs each probe session
# as it opens or closes, with the principal its certificate proved.
#
# Every runbook names its executor and its senders as exact principals:
# "patient:<name>" is only the service's own SDK or BEAM probe, with the
# certificate for spiffe://heals.dev/patient/<name>; "probe:k8s" is only
# heal-k8s, with the certificate for spiffe://heals.dev/probe/k8s. So the
# checkout app can't make heal-k8s roll back its own deployment, and
# heal-k8s's reports can't trigger the app's circuit breaker.
require Logger

runbooks = [
  %{
    name: "checkout/payment_gateway_down",
    patient: "checkout",
    kind: "crash",
    source: "payments-gateway",
    executor: "patient:checkout",
    senders: ["patient:checkout"],
    reason: "checkout's payment gateway is failing: open the circuit to the fallback queue.",
    steps: [%{remedy: "open_circuit", params: %{}}]
  },
  %{
    name: "checkout/crash_loop_after_deploy",
    patient: "checkout",
    kind: "crash",
    source: "deployment/checkout",
    executor: "probe:k8s",
    senders: ["probe:k8s"],
    reason: "checkout is crash-looping after a deploy: return it to its previous revision.",
    steps: [%{remedy: "rollback_rollout", params: %{"workload" => "{{source}}"}}]
  },
  %{
    name: "payments/poison_message",
    patient: "payments",
    kind: "crash",
    source: "payments-consumer",
    executor: "patient:payments",
    senders: ["patient:payments"],
    reason: "A poison payment blocks the queue: quarantine it.",
    steps: [%{remedy: "quarantine_message", params: %{}}]
  },
  %{
    name: "notifications/bad_config",
    patient: "notifications",
    kind: "crash",
    source: "notifications-sender",
    executor: "patient:notifications",
    senders: ["patient:notifications"],
    reason: "Every send fails since a config push: put the last known-good config back.",
    steps: [%{remedy: "revert_config", params: %{}}]
  },
  %{
    name: "orders/orders_gave_up",
    patient: "orders",
    kind: "supervisor_gave_up",
    source: "Elixir.PatientZero.Orders.Supervisor",
    executor: "patient:orders",
    senders: ["patient:orders"],
    reason: "The orders supervisor gave up: quarantine the poison order, restart the subtree.",
    steps: [
      %{remedy: "quarantine_message", params: %{}},
      %{
        remedy: "restart_child",
        params: %{"supervisor" => "Elixir.Orders.Supervisor", "child" => "{{source}}"}
      }
    ]
  }
]

# Dependency symptoms (a "vital" signal, source "dependency_degraded",
# subject the dependency) are context, and no runbook here matches them: the
# dependency's own probe reports the root cause, and its runbook heals it.
# Once it is healed the symptoms stop and their incidents close untreated.
Application.put_env(:healer, :runbooks, runbooks)

# Incidents close after 45 s without signals (default 5 min), so a fault's
# incidents close, and the Scribe writes their reports, within the demo. 45 s
# is past the 10 s grace and 30 s settle window of a treatment.
Application.put_env(
  :healer,
  :triage,
  Keyword.put(Application.fetch_env!(:healer, :triage), :quiet_after_ms, 45_000)
)
{:ok, _} = Application.ensure_all_started(:healer)

link = Application.get_env(:healer, :probe_link)

Logger.info(
  "playground: healer up on #{:inet.ntoa(link[:ip])}:#{link[:port]}, " <>
    "tls: #{link[:tls] != nil}, runbooks: #{Enum.map_join(runbooks, ", ", & &1.name)}"
)

# Probe sessions as they come and go, by the principal each certificate
# proved: "patient:<name>" or "probe:<id>" over mutual TLS; a plaintext
# loopback probe would show as "loopback:<name>".
sessions = fn ->
  Healer.SessionRegistry
  |> Registry.select([{{:"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
  |> MapSet.new(fn {patient, m} ->
    {patient, m.principal, m.probe_kind, Enum.sort(m.remedies), m.session_id}
  end)
end

# A probe's Hello names its kind and remedies and the patient, so they are
# logged quoted and cut short: a newline in one can't forge a session line.
q = fn value -> value |> to_string() |> String.slice(0, 100) |> inspect() end

watch = fn watch, seen ->
  Process.sleep(1_000)
  now = sessions.()

  for {patient, principal, kind, remedies, id} <- MapSet.difference(now, seen) do
    Logger.info(
      "playground: session up patient=#{q.(patient)} principal=#{q.(principal)} probe=#{q.(kind)} " <>
        "remedies=#{q.(Enum.join(Enum.take(remedies, 20), ","))} session=#{q.(String.slice(id, 0, 8))}"
    )
  end

  for {patient, principal, _, _, id} <- MapSet.difference(seen, now) do
    Logger.info(
      "playground: session down patient=#{q.(patient)} principal=#{q.(principal)} session=#{q.(String.slice(id, 0, 8))}"
    )
  end

  watch.(watch, now)
end

watch.(watch, MapSet.new())
