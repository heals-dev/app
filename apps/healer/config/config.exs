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

if config_env() == :test do
  config :healer, Healer.Repo, pool: Ecto.Adapters.SQL.Sandbox
  config :logger, level: :warning
end
