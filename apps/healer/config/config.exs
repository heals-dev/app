import Config

config :healer, ecto_repos: [Healer.Repo]

# DEV/TEST credentials match tools/dev/compose.yml. Production reads DATABASE_URL (runtime.exs).
config :healer, Healer.Repo,
  username: "heals",
  password: "heals-dev-only",
  hostname: "localhost",
  # HEALS_DB_PORT: for running the tests inside a container (tools/ci-container.sh).
  port: String.to_integer(System.get_env("HEALS_DB_PORT", "5433")),
  database: "heals_#{config_env()}",
  pool_size: 10

config :healer, :probe_link,
  # Without tls, the endpoint only starts on loopback. With tls, every probe
  # needs a client certificate (spiffe://heals.dev/patient/<name> or /probe/<id>).
  ip: {127, 0, 0, 1},
  tls: nil,
  trust_domain: "heals.dev",
  # Multi-patient probes (e.g. the Kubernetes operator): id => :any | [patients].
  multi_patient_probes: %{},
  port: 7443,
  start: config_env() != :test

config :healer, :http_ingest,
  # Alertmanager webhook and OTLP/HTTP JSON. Without tls it only starts on
  # loopback; set HEALS_INGEST_TOKEN to require a bearer token.
  ip: {127, 0, 0, 1},
  port: 7480,
  tls: nil,
  token: nil,
  start: config_env() != :test

config :healer, :triage,
  # An incident with no new signals for this long is closed.
  quiet_after_ms: 5 * 60 * 1000,
  max_batch_size: 500,
  record_timeout_ms: 5_000,
  close_stale_on_start: config_env() != :test,
  heartbeat_seconds: 15

config :healer, :healing,
  # Off in tests unless a test turns it on.
  enabled: config_env() != :test,
  # observe | assist | autopilot (docs/05-safety-and-guardrails.md); per patient in modes.
  mode: :assist,
  modes: %{},
  # HEALS_KILL_SWITCH=1: every patient drops to observe.
  kill_switch: false,
  # Health verdict window, settle window after a treatment, per-step deadline.
  window_ms: 60_000,
  settle_ms: 30_000,
  # Failures in the first grace_ms after the last step don't count: a rollout
  # takes a moment, and the old pods can still report one more crash.
  grace_ms: 10_000,
  step_timeout_ms: 15_000,
  # The same incident is not re-proposed within this time.
  cooldown_ms: 60_000,
  limits: %{per_patient: 3, per_fingerprint: 2, window_ms: 10 * 60 * 1000}

# The treatment signing key (HEALS_SIGNING_KEY in production). Dev creates
# one on first start; probes pin tools/dev/keys/healer.pub.json.
config :healer, :signing,
  key_file:
    if(config_env() == :dev, do: Path.expand("../../../tools/dev/keys/healer.key.json", __DIR__)),
  key_id: "healer-dev",
  generate_if_missing: config_env() == :dev

# Runbooks: incident -> treatment, as data (Healer.Healing.Runbooks).
config :healer, :runbooks, [
  %{
    name: "patient_zero/orders_gave_up",
    patient: "patient_zero",
    kind: "supervisor_gave_up",
    source: "Elixir.PatientZero.Orders.Supervisor",
    reason: "The orders supervisor gave up: quarantine the poison order, restart the subtree.",
    steps: [
      %{remedy: "quarantine_message", params: %{}},
      %{
        remedy: "restart_child",
        params: %{"supervisor" => "Elixir.PatientZero.Supervisor", "child" => "{{source}}"}
      }
    ]
  },
  %{
    name: "inventory/stuck_cache",
    patient: "inventory",
    kind: "crash",
    source: "stock-cache",
    reason: "The stock cache is stuck: flush it.",
    steps: [%{remedy: "flush_cache", params: %{}}]
  },
  %{
    name: "payments/poison_message",
    patient: "payments",
    kind: "crash",
    source: "payments-consumer",
    reason: "A poison payment blocks the queue: quarantine it.",
    steps: [%{remedy: "quarantine_message", params: %{}}]
  },
  %{
    name: "checkout/payment_gateway_down",
    patient: "checkout",
    kind: "crash",
    source: "payments-gateway",
    reason: "checkout's payment gateway is failing: open the circuit to the fallback queue.",
    steps: [%{remedy: "open_circuit", params: %{}}]
  },
  %{
    name: "checkout/crash_loop_after_deploy",
    patient: "checkout",
    kind: "crash",
    source: "deployment/checkout",
    reason: "checkout is crash-looping: return the deployment to its previous revision.",
    steps: [%{remedy: "rollback_rollout", params: %{"workload" => "{{source}}"}}]
  }
  # A flag remedy (heal-k8s set_flag, flagd ConfigMap labelled for the patient):
  # turn a new code path off when it starts failing. Kept as an example.
  # %{
  #   name: "checkout/new_flow_failing",
  #   patient: "checkout",
  #   kind: "crash",
  #   source: "deployment/checkout",
  #   steps: [%{remedy: "set_flag",
  #             params: %{"configmap" => "checkout-flags", "flag" => "new-checkout", "variant" => "off"}}]
  # }
]

if config_env() == :test do
  config :healer, Healer.Repo, pool: Ecto.Adapters.SQL.Sandbox
  config :logger, level: :warning

  config :healer, :signing,
    key_file: Path.join(System.tmp_dir!(), "heals-test-keys/healer.key.json"),
    key_id: "healer-test",
    generate_if_missing: true
end
