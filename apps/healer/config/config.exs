import Config

config :healer, ecto_repos: [Healer.Repo]

config :healer, Healer.Repo, pool_size: 10

# Query logs (with their parameters) only in dev: Healer.Repo turns them off
# elsewhere. Production logs from :info up.
if config_env() == :dev, do: config(:healer, Healer.Repo, log: :debug)
if config_env() == :prod, do: config(:logger, level: :info)

# Dev and test only; the credentials match tools/dev/compose.yml. Production
# reads DATABASE_URL (runtime.exs).
if config_env() in [:dev, :test] do
  # HEALS_DB_PASSWORD, else the dev scripts' random one
  # (tools/dev/keys/postgres.password, tools/dev/env.sh), else the fixed one
  # of a dev Postgres volume made before that file existed (and CI's
  # throwaway service).
  dev_db_password = Path.expand("../../../tools/dev/keys/postgres.password", __DIR__)

  config :healer, Healer.Repo,
    username: "heals",
    password:
      System.get_env("HEALS_DB_PASSWORD") ||
        (File.regular?(dev_db_password) && String.trim(File.read!(dev_db_password))) ||
        "heals-dev-only",
    hostname: "localhost",
    # HEALS_DB_PORT: for running the tests inside a container (tools/ci-container.sh).
    port: String.to_integer(System.get_env("HEALS_DB_PORT", "5433")),
    database: "heals_#{config_env()}"
end

# The largest gRPC message the probe link takes or sends (grpc's default is
# 2 GiB): probes send batches of at most 1 MiB of signals (plus a few bytes
# of framing each), and a Hello is bounded far below this
# (Healer.ProbeLink.Session). Each of a sender's streams may hold one
# incomplete message for up to twice message_timeout_ms, and at most
# max_incomplete_per_peer of them may at once (Healer.ProbeLink.Framing).
config :grpc, max_message_length: 1_310_720

config :healer, :probe_link,
  # With tls, every probe needs a client certificate (spiffe://heals.dev/patient/<name>
  # or /probe/<id>). Without tls, nothing proves who a probe is: any local process
  # could report for any patient. So plaintext is an explicit opt-in
  # (insecure_loopback, HEALS_INSECURE_LOOPBACK=1), only on loopback, set here for
  # test only (tools/dev/healer.sh sets the variable when it runs without TLS);
  # and in that mode treatments are only suggested, never run on their own,
  # unless insecure_loopback_act (HEALS_INSECURE_LOOPBACK_ACT=1).
  ip: {127, 0, 0, 1},
  tls: nil,
  insecure_loopback: config_env() == :test,
  insecure_loopback_act: config_env() == :test,
  trust_domain: "heals.dev",
  # Multi-patient probes (e.g. the Kubernetes operator): id => :any | [patients].
  multi_patient_probes: %{},
  port: 7443,
  # Signals one sender may send, across all its sessions (a multi-patient
  # probe's certificate is one sender; any other probe is its patient): a token
  # bucket, refilled at signals_per_second up to signals_burst. Signals past it
  # are rejected in the BatchAck, which asks the probe to send them again.
  signals_per_second: 200,
  signals_burst: 1000,
  # Of a multi-patient probe's signals, one patient's may take at most this
  # (a bucket per patient, below the shared one).
  patient_signals_per_second: 50,
  patient_signals_burst: 250,
  # Sessions one sender may have open, for all its patients together (replicas
  # each have one; a multi-patient probe has one per patient); a Hello past it
  # is refused. A single-patient certificate (spiffe://.../patient/<name>)
  # needs only one per replica: max_sessions_per_patient.
  max_sessions_per_sender: 1000,
  max_sessions_per_patient: 128,
  # Bytes of Hello data (remedy descriptors and names) one sender's sessions
  # may keep together; a Hello past it is refused. One Hello is at most 64 KiB
  # (Healer.ProbeLink.Session).
  max_hello_bytes_per_sender: 16 * 1024 * 1024,
  # A stream must send its Hello within hello_timeout_ms, then some message at
  # least every idle_timeout_ms (default: four heartbeat intervals); otherwise
  # it is closed. A peer (its certificate's identity under TLS, else its
  # address) may have max_pending_per_peer streams waiting for their Hello.
  hello_timeout_ms: 10_000,
  idle_timeout_ms: nil,
  # A message that has begun to arrive must be complete within
  # message_timeout_ms (checked every that long: closed within twice it);
  # until then its bytes are buffered for the stream (Healer.ProbeLink.Server).
  message_timeout_ms: 5_000,
  # Of a peer's streams, at most this many may be inside a message at once
  # (each holds up to max_message_length until it is complete), counted
  # from its length prefix to its last byte; one past it is refused as its
  # prefix arrives (Healer.ProbeLink.Framing).
  max_incomplete_per_peer: 16,
  max_pending_per_peer: 64,
  # Streams a peer may open: a token bucket (a multi-patient probe opens one
  # per patient at once). Past it a stream is refused before it is read, and
  # its connection is closed (Healer.ProbeLink.Gate). A connection may have
  # at most max_streams_per_connection streams open at once (probes open one).
  max_streams_per_connection: 16,
  # A connection that sends nothing (not even a heartbeat) this long is
  # closed, streams or not; the endpoint holds at most max_connections, and
  # one client certificate at most max_connections_per_peer (TLS only; a
  # multi-patient probe opens one per patient).
  connection_idle_timeout_ms: 120_000,
  max_connections: 16_384,
  max_connections_per_peer: 1_100,
  # Under TLS, a handshake not done in handshake_timeout_ms is ended, and one
  # remote address (an IPv6 address by its first handshake_ipv6_prefix bits)
  # may have at most max_handshakes_per_address unfinished at once, one IPv6
  # prefix of each max_handshakes_per_ipv6_prefix {bits, max} at most max,
  # and the endpoint at most max_handshakes in all (nil: an eighth of
  # max_connections); past one of them the
  # oldest unfinished handshake under it is closed
  # (Healer.ProbeLink.Transport). A connection counts toward
  # max_connections_per_peer once its handshake is done (it proved its
  # certificate's key, Healer.ProbeLink.Connections); past it, it is closed.
  handshake_timeout_ms: 3_000,
  max_handshakes_per_address: 128,
  handshake_ipv6_prefix: 64,
  max_handshakes_per_ipv6_prefix: [{56, 256}, {48, 512}],
  max_handshakes: nil,
  # New TLS handshakes, before any of that: a token bucket per address
  # (counted as max_handshakes_per_address counts it) and one for the
  # endpoint (Healer.HandshakeRate); a connection past either is closed
  # before its handshake starts. The bursts let a thousand probes behind
  # one SNAT address, and a quarter of max_connections in all, reconnect at
  # once after a healer restart.
  handshakes_per_second_per_address: 50,
  handshakes_burst_per_address: 1_000,
  handshakes_per_second: 500,
  handshakes_burst: 4_096,
  # Replies queued for a probe that doesn't read them: at most these many
  # bytes a stream and a connection, and a send waits at most send_timeout_ms
  # for room; then its stream ends (a treatment step on it times out as a
  # step whose outcome is unknown).
  max_stream_buffer_bytes: 262_144,
  max_connection_buffer_bytes: 1_048_576,
  send_timeout_ms: 10_000,
  # How often an open stream's client certificate is checked again (expired,
  # or on a deny list changed since it opened); it is closed if it fails.
  recheck_ms: 60_000,
  # Elements (as the wire check counts them) of the messages one peer's
  # streams may be decoding or handling at once; a message past it ends its
  # stream undecoded (Healer.ProbeLink.Codec). One message holds at most
  # 262_144 (HealProtocol.ProtoCodec), so this is two at their cap.
  max_decode_elements_per_sender: 524_288,
  # Messages of any type one sender may send, across all its sessions: a
  # token bucket. Past it a message is dropped unanswered; a session that
  # keeps sending past it (an overdraft of more than a burst) is closed.
  messages_per_second: 200,
  messages_burst: 2000,
  # Warnings one sender's sessions may write together; the rest are dropped
  # and counted.
  log_lines_per_second: 1,
  log_lines_burst: 10,
  # Lines about streams the healer refuses or closes: each peer's within the
  # budget above, then all peers' together within this one.
  stream_log_lines_per_second: 10,
  stream_log_lines_burst: 100,
  start: config_env() != :test

config :healer, :http_ingest,
  # Alertmanager webhook and OTLP/HTTP. Without tls it only starts on
  # loopback; off loopback it needs TLS and a token (Healer.Ingest.Access).
  ip: {127, 0, 0, 1},
  port: 7480,
  tls: nil,
  # One token for every patient (HEALS_INGEST_TOKEN), or tokens that each name
  # their patients (HEALS_INGEST_TOKENS): [%{token: "...", patients: ["checkout"]}].
  token: nil,
  tokens: [],
  # crash and supervisor_gave_up are probe kinds; ingest may send them only
  # when this (or a token's probe_kinds: true) says so.
  allow_probe_kinds: false,
  # Without any token, ingest needs this explicit opt-in (loopback only, for
  # local development; HEALS_INGEST_INSECURE_LOOPBACK=1), set here for test only.
  insecure_loopback: config_env() == :test,
  max_signals: 500,
  # Per sender (each token; tokenless loopback ingest is one sender): token
  # buckets for requests and for signals. Past them: 429 with Retry-After.
  # A sender for several patients also has a signal bucket per patient,
  # below its own, so one patient's flood can't use it up for the others.
  rate_limit: [
    requests_per_second: 50,
    request_burst: 200,
    signals_per_second: 200,
    signal_burst: 2_000,
    patient_signals_per_second: 50,
    patient_signal_burst: 500
  ],
  # A gzip body is inflated to at most this many bytes.
  max_inflated_bytes: 4_000_000,
  # Requests one sender may have read, decoded and recorded at once; past
  # it: 429 before the body is read.
  max_decodes_per_sender: 4,
  # Connections the listener holds at once (32 addresses' shares), and how
  # long one may be silent.
  max_connections: 4_096,
  read_timeout_ms: 15_000,
  # Connections one remote address (an IPv6 /64) may hold, and one IPv6 /56
  # and /48 together, checked at accept; a request's headers and body must
  # be in within request_timeout_ms, or the connection is closed; keep-alive
  # serves at most max_requests_per_connection requests (Healer.HTTP.Listener).
  max_connections_per_address: 128,
  max_connections_per_ipv6_prefix: [{56, 256}, {48, 512}],
  request_timeout_ms: 60_000,
  max_requests_per_connection: 100,
  # Proxies in front of this listener whose forwarding header names the
  # client (Healer.HTTP.Forwarded): CIDRs, none by default
  # (HEALS_INGEST_TRUSTED_PROXIES). A request from one counts under the client's
  # address (the rightmost address in forwarded_header that is no trusted
  # proxy), with the client's own share of connections while it is handled;
  # the proxy's connections are held only to max_connections_per_proxy (nil:
  # only to max_connections). List only addresses the proxy alone connects
  # from: any other client there could name whatever address it likes.
  trusted_proxies: [],
  forwarded_header: "x-forwarded-for",
  max_connections_per_proxy: nil,
  start: config_env() != :test

config :healer, :triage,
  # An incident with no new signals for this long is closed.
  quiet_after_ms: 5 * 60 * 1000,
  # Past this many open incidents for a patient from one principal (sender),
  # that principal's new fingerprints for it share one overflow incident
  # (Healer.Triage), so one sender can't use up the patient's room for others.
  max_open_per_patient: 100,
  # All patients together; past it signals share one global overflow incident.
  max_open_total: 5_000,
  # One sender (an ingest token, a multi-patient probe's certificate; any other
  # probe counts per patient); past it that sender's new fingerprints share its
  # own overflow incident, so it can't fill the global cap for everyone else.
  max_open_per_principal: 500,
  # A signal's stored data (Healer.Triage.normalize): at most this many entries
  # in any one map or list, values in all, and bytes of JSON. The excess is
  # dropped (map keys in sorted order) and counted under "_truncated". 65
  # entries keep every bucket of a histogram with the most bounds (64).
  data_max_entries: 65,
  data_max_elements: 512,
  data_max_bytes: 16_384,
  # The probe link's Welcome announces at most the sender's signal burst
  # (probe_link signals_burst, and patient_signals_burst for a multi-patient
  # probe): a probe resends a batch whole, so a larger one never fits.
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
  # How long a fix is watched before its verdict (HEALS_SETTLE_MS in runtime.exs; :infinity keeps watching).
  settle_ms: 30_000,
  # With no settle limit: how often the health is recorded, and the fix is kept.
  observe_ms: 60_000,
  # Failures in the first grace_ms after the last step don't count: a rollout
  # takes a moment, and the old pods can still report one more crash.
  grace_ms: 10_000,
  step_timeout_ms: 15_000,
  # A containment step's deadline (containment_remedies below): heal-k8s with
  # --networkpolicy-check answers only once the network plugin enforces the
  # isolation: up to its --networkpolicy-check-timeout (90 s, at most 2 min), then the undo.
  containment_step_timeout_ms: 180_000,
  # After a step got no answer, how long a late answer is still waited for
  # (the probe admits it until expiry plus 30 s of skew); none: interrupted.
  late_result_ms: 60_000,
  # The same incident is not re-proposed within this time.
  cooldown_ms: 60_000,
  # Remedies that contain rather than repair: a treatment that applied one
  # is kept whatever the verdict after the settle window (a compromised
  # workload crashing must not undo its own isolation); a person lifts it.
  containment_remedies: ["isolate_workload", "deny_egress", "quarantine_pod"],
  # The security class (Healer.Healing.Security): rules naming the senders,
  # and optionally the sources or kinds, whose signals make an incident a
  # security incident. Every treatment of one waits for approval, captures
  # evidence first, and freezes the patient for auto-heal until a person
  # lifts it. An ingest token with security: true is such a sender too.
  # [%{sender: "ingest:falco"},
  #  %{sender: "ingest:alertmanager", sources: ["KyvernoPrivilegedContainer"]}]
  security_signals: [],
  # Treatments that acted, per patient and per fingerprint, and proposals of
  # any outcome per patient (denied ones too) and per sender charged (all
  # its patients), within window_ms; counted from approval.
  limits: %{
    per_patient: 3,
    per_fingerprint: 2,
    proposals_per_patient: 20,
    proposals_per_principal: 100,
    window_ms: 10 * 60 * 1000
  },
  # Incidents considered at once (one per patient), outside the healing
  # process.
  max_considering: 4

# Health contracts (Healer.Healing.Contracts, docs/21-health-contracts.md):
# per patient glob, named rules over recent signals and vitals. A patient no
# contract covers has the built-in rule only (a crash or a supervisor giving
# up in the healing window). More from a JSON file: HEALS_CONTRACTS_FILE.
config :healer, :contracts, [
  %{
    patient: "patient_zero",
    rules: [
      # PatientZero.Faults :slow_dependency: charges time out at 300 ms.
      %{
        name: "charge_latency",
        vital: "payments.charge",
        agg: :p95,
        above: 250,
        window_ms: 30_000
      },
      %{name: "charge_errors", error_rate: "payments.charge", above: 0.5, window_ms: 30_000}
    ]
  }
]

# Evaluating a contract: at most max_samples readings a rule (the newest),
# and the whole contract within timeout_ms (past it: :unknown).
config :healer, :contract_eval, max_samples: 1_000, timeout_ms: 5_000

# Healer.Healing.Contract.Watch: how often connected patients' contracts are
# checked for breaches (nil: never; tests check by hand), how often a breach
# that lasts is signalled again, and how many patients a round.
config :healer, :contract_watch,
  interval_ms: if(config_env() == :test, do: nil, else: 5_000),
  repeat_ms: 30_000,
  # Patients a round, in name order from where the last round stopped;
  # evaluated `concurrency` at a time, each within patient_timeout_ms, the
  # round within round_ms (the next carries on).
  max_patients: 1_000,
  concurrency: 4,
  patient_timeout_ms: 15_000,
  round_ms: 30_000

# Stored signals (Healer.Retention): kept at most max_age_days after they
# arrived, at most max_rows_per_patient per patient (the senders with the
# most rows give theirs up first, oldest first) and max_rows_per_sender per
# sender for all its patients; closed incidents no treatment refers to go
# max_age_days after closing. Pruned every interval_ms (nil: never; tests
# prune by hand). The intent log, treatments and treated incidents are
# never pruned.
config :healer, :retention,
  max_age_days: 30,
  max_rows_per_patient: 100_000,
  max_rows_per_sender: 1_000_000,
  # Closed incidents no treatment refers to, besides max_age_days: at most
  # this many per patient and in all, the oldest go first.
  max_closed_incidents_per_patient: 10_000,
  max_closed_incidents: 1_000_000,
  batch: 10_000,
  interval_ms: if(config_env() == :test, do: nil, else: 600_000)

# Learning down the ladder (Healer.Learning, docs/19-learning.md): incident
# reports, runbook candidates from kept, human-approved treatments, learned
# runbooks (promoted by a human only), similar incidents.
config :healer, :learning,
  # Off in tests unless a test turns it on.
  enabled: config_env() != :test,
  # A learned runbook graduates from assist to auto after this many kept runs
  # in a row (all level <= 2 and reversible); nil: never. 5 is a reasonable
  # value when you enable it.
  auto_after: nil,
  # A learned runbook in auto drops back to assist when demote_after of its
  # last demote_window runs were not kept.
  demote_window: 5,
  demote_after: 2,
  # Database runbooks are cached this long (changes made here clear it).
  cache_ms: 5_000,
  max_pending_per_patient: 20,
  # Reports of incidents that had no treatment (cheap for a sender to make,
  # never deleted): at most this many an hour for each sender, for each
  # patient, and the total for all patients together (tests write many; a
  # test of the budget sets it). An operator's `report` is outside the budget.
  untreated_reports_per_hour_per_sender: if(config_env() == :test, do: 1_000_000, else: 50),
  untreated_reports_per_hour: if(config_env() == :test, do: 1_000_000, else: 100),
  untreated_reports_per_hour_total: if(config_env() == :test, do: 1_000_000, else: 1_000),
  similar: [window_days: 30, scan: 500, min_score: 0.3, timeout_ms: 2_000]

# Approvals that reach people (Healer.Approvals, docs/18-approvals-and-heal-modes.md).
config :healer, :approvals,
  # A request nobody answers in time expires; the treatment never runs.
  expiry_ms: 30 * 60 * 1000,
  # Distinct approvers needed, by reversibility and level (the most that
  # applies), 1 to 5; per patient glob in patients:
  #   [{"payments/*", [required: [reversible: 2], expiry_ms: 600_000]}]
  required: [reversible: 1, forward_only: 2, level_4: 2],
  patients: [],
  # Pending requests of one patient and executor (the patient's own app
  # can't fill the room of the operator probe's treatments of it).
  max_pending_per_patient: 20,
  # Requests charged to one sender: the one whose signals the runbook acts
  # on (a contract breach: the probe that will act).
  max_pending_per_principal: 200,
  max_pending_total: 1_000,
  # Fully approved requests that wait, per patient, for its executor to be
  # free of another treatment; past it an approval is refused (queue_full).
  max_queued_per_patient: 3,
  # How often expired requests and changed plans are swept (nil: never; tests
  # sweep by hand).
  sweep_ms: if(config_env() == :test, do: nil, else: 5_000),
  # PBKDF2-HMAC-SHA-384 iterations for new personal tokens.
  token_iterations: if(config_env() == :test, do: 1_000, else: 210_000),
  # Channels on at once (Healer.Approvals.Channel); identity methods for
  # bearer tokens (Healer.Approvals.Approvers): add Healer.Approvals.OIDC to
  # accept OIDC tokens (HEALS_OIDC_ISSUER does).
  channels: [Healer.Approvals.Channel.API, Healer.Approvals.Webhook],
  identities: [Healer.Approvals.Approvers.Token],
  # OIDC sign-in for approvers (Healer.Approvals.OIDC). providers: a list of
  #   [issuer: "https://idp.example.com", client_id: "heals", audience: nil,
  #    token_types: [:id_token], algs: nil (every asymmetric one),
  #    map_by: [:subject] | [:subject, :email], email_domains: [],
  #    ca_file: nil (system CAs), groups_claim: "groups",
  #    group_roles: [] (off; e.g. [{"oncall", ["checkout/*=approve"]}])]
  oidc: [
    providers: [],
    skew_s: 60,
    max_age_s: 3_600,
    jwks_ttl_ms: 3_600_000,
    jwks_min_refresh_ms: 60_000,
    jwks_max_stale_ms: 86_400_000,
    max_keys: 32,
    http_timeout_ms: 5_000,
    max_body: 65_536
  ],
  # Webhooks (Healer.Approvals.Webhook), inline or from a JSON file
  # (HEALS_APPROVAL_WEBHOOKS_FILE).
  webhooks: [],
  webhooks_file: nil,
  webhook_delivery: [
    max_queue: 1_000,
    max_queue_per_webhook: 250,
    max_queue_per_patient: 25,
    # Events about requests charged to one sender (one that reports for
    # many patients can't fill a webhook's queue).
    max_queue_per_principal: 50,
    max_concurrency: 4,
    max_concurrency_per_webhook: 1,
    max_attempts: 8,
    base_ms: 1_000,
    max_ms: 60_000,
    timeout_ms: 10_000
  ],
  # A signed callback is fresh within this many seconds either way.
  callback_skew_s: 300

# The approvals API and the heals CLI's endpoint (Healer.Approvals.Router).
# Without tls it only starts on loopback.
config :healer, :approvals_api,
  ip: {127, 0, 0, 1},
  port: 7490,
  tls: nil,
  rate_limit: [
    per_address_per_second: 10,
    per_address_burst: 30,
    per_token_per_second: 5,
    per_token_burst: 20
  ],
  # Connections the listener holds at once (32 addresses' shares), and how
  # long one may be silent.
  max_connections: 1_024,
  read_timeout_ms: 15_000,
  # Connections one remote address (an IPv6 /64) may hold, and one IPv6 /56
  # and /48 together, checked at accept; a request's headers and body must
  # be in within request_timeout_ms, or the connection is closed; keep-alive
  # serves at most max_requests_per_connection requests (Healer.HTTP.Listener).
  max_connections_per_address: 32,
  max_connections_per_ipv6_prefix: [{56, 64}, {48, 128}],
  request_timeout_ms: 30_000,
  max_requests_per_connection: 100,
  # Proxies in front of this listener whose forwarding header names the
  # client (Healer.HTTP.Forwarded): CIDRs, none by default
  # (HEALS_APPROVALS_TRUSTED_PROXIES). A request from one counts under the client's
  # address (the rightmost address in forwarded_header that is no trusted
  # proxy), with the client's own share of connections while it is handled;
  # the proxy's connections are held only to max_connections_per_proxy (nil:
  # only to max_connections). List only addresses the proxy alone connects
  # from: any other client there could name whatever address it likes.
  trusted_proxies: [],
  forwarded_header: "x-forwarded-for",
  max_connections_per_proxy: nil,
  start: config_env() != :test

# The treatment signing key (HEALS_SIGNING_KEY in production). Dev creates
# one on first start; probes pin tools/dev/keys/healer.pub.json.
config :healer, :signing,
  key_file:
    if(config_env() == :dev, do: Path.expand("../../../tools/dev/keys/healer.key.json", __DIR__)),
  key_id: "healer-dev",
  generate_if_missing: config_env() == :dev

# The intent log's chain key (HEALS_INTENT_LOG_KEY, at least 32 bytes;
# Healer.Healing.IntentLog). Only the tests carry a fixed one, which the
# healer refuses anywhere else (Healer.RuntimeConfig.intent_log_key/2). Dev
# reads the dev scripts' random one (tools/dev/keys/intent_log.key, made by
# tools/dev/env.sh) and, without it or the variable, doesn't start.
cond do
  config_env() == :test ->
    config :healer, :intent_log, key: "heals-dev-only-intent-log-key-not-for-production"

  config_env() == :dev ->
    dev_intent_log_key = Path.expand("../../../tools/dev/keys/intent_log.key", __DIR__)

    if File.regular?(dev_intent_log_key),
      do: config(:healer, :intent_log, key: String.trim(File.read!(dev_intent_log_key)))

  true ->
    :ok
end

# A released healer takes its runbooks, security_signals, modes and
# quiet_after_ms from a JSON file instead (HEALS_POLICY_FILE,
# Healer.Healing.PolicyFile): each key the file has replaces the value here.
#
# Runbooks: incident -> treatment, as data (Healer.Healing.Runbooks). Each
# names the probe that runs it (`executor:`, default :patient: the patient's
# own in-app or SDK probe; :probe: any multi-patient probe allowed for the
# patient; "probe:<id>": that one probe, by its certificate) and is triggered
# only by signals from `senders:` (default: [executor]).
#
# A runbook that drives an infrastructure remedy (a rollout, a flag, a
# scale) names the exact operator principal as executor and sender, such as
# "probe:k8s" for the certificate spiffe://<domain>/probe/k8s
# (tools/dev/certs.sh). With :probe, any multi-patient probe the operator
# allows for the patient could trigger it with one report, and the heal-k8s
# session would carry it out. Use the principal your heal-k8s certificate
# names. On a plaintext loopback link (development) the probe counts as any
# principal for its patient, so the kind demo works unchanged.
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
    # A breach of patient zero's charge_latency contract rule (not a crash).
    name: "patient_zero/slow_payments",
    patient: "patient_zero",
    contract: "charge_latency",
    reason: "Charges are slow: open the circuit to the payment gateway.",
    steps: [%{remedy: "open_circuit", params: %{}}]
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
    # Run by heal-k8s (spiffe://<domain>/probe/k8s), and triggered only by
    # its own reports, not by any other multi-patient probe.
    executor: "probe:k8s",
    senders: ["probe:k8s"],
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
  #   executor: "probe:k8s",
  #   senders: ["probe:k8s"],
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
