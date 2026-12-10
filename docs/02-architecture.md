# 02 — Architecture (draft)

## Big picture

Two halves, deliberately on **separate BEAM nodes** so the healer does not share
the patient's fate (a patient that OOMs must not take its doctor with it):

```mermaid
flowchart LR
  subgraph Patient node
    APP[Patient app<br/>Phoenix / workers]
    PROBE[heal_probe<br/>thin library]
    APP -- telemetry, logs, crashes --> PROBE
  end

  subgraph Healer node
    INGEST[Symptom ingest]
    TRIAGE[Triage + correlator]
    AGENTS[Agent pool<br/>Diagnostician / Planner / Surgeon]
    POLICY[Policy gate]
    EXEC[Remedy executor]
    KB[(Knowledge<br/>incidents, runbooks)]
    UI[Console<br/>LiveView, optional]
  end

  PROBE -- signals over dist. Erlang --> INGEST
  INGEST --> TRIAGE --> AGENTS --> POLICY --> EXEC
  EXEC -- remedy calls --> PROBE
  AGENTS <--> KB
  TRIAGE <--> KB
  UI <--> POLICY
```

- **heal_probe** (inside the patient): tiny, dependency-light. Collects
  symptoms, exposes a *read-only* introspection API and an *allow-listed*
  remedy API. Has no LLM, no intelligence. Must be safe to ship in production.
- **healer** (its own node/release): everything smart. Can be restarted,
  upgraded, or switched off without touching the patient.
- Connection: distributed Erlang **in dev only** (simple, native). In production,
  mTLS with a narrow, versioned protocol, because a shared Erlang cookie means
  full remote code execution. See [09-security-model.md](09-security-model.md).
  The same protocol serves every probe and SDK: [14-protocol.md](14-protocol.md).

A "local mode" can run both in one node for dev and tests.

## The control loop

```mermaid
sequenceDiagram
  participant P as Probe (patient)
  participant T as Triage
  participant R as Runbook engine (L1/L2)
  participant D as Diagnostician (L3)
  participant PL as Planner
  participant G as Policy gate
  participant X as Executor
  P->>T: symptom signals
  T->>T: correlate into incident
  T->>R: match reflex/runbook?
  alt known problem
    R->>G: treatment
  else unknown / runbook failed
    T->>D: investigate incident
    D->>P: read-only tools (state, logs, metrics)
    D->>PL: diagnosis + evidence
    PL->>G: treatment (remedies + verify + rollback)
  end
  G->>G: check policy, budget, blast radius
  G-->>X: approved (or wait for human)
  X->>P: apply remedy
  X->>P: verify vital signs
  alt not healthy
    X->>P: rollback
    X->>T: escalate one rung
  end
  X->>T: close incident, write to knowledge
```

## Healer supervision tree

```
Healer.Application
├── Healer.Repo                      (Postgres: incidents, runbooks, audit log)
├── Healer.PubSub                    (Phoenix.PubSub, also feeds the console)
├── Healer.PatientRegistry           (connected patients + their capabilities)
├── Healer.Ingest.Supervisor
│   └── one ingest process per patient connection
├── Healer.Triage                    (correlates symptoms → incidents)
├── Healer.Incident.Supervisor       (DynamicSupervisor)
│   └── Healer.Incident.Case         one process per open incident = its state machine
│       ├── agents spawned for this incident (Jido agents)
│       └── timers: budget, timeout, verification window
├── Healer.Runbooks                  (L1/L2 rules engine)
├── Healer.Policy                    (gate: autonomy level, budgets, approvals)
├── Healer.Executor                  (serialised per patient; the only writer)
└── HealerWeb.Endpoint               (optional LiveView console)
```

Design choices worth noting:

- **One process per incident.** The incident is a state machine
  (`open → diagnosing → planning → awaiting_approval → treating → verifying →
  resolved | escalated`). `:gen_statem` or a Jido agent fits well. If the
  incident process crashes, it restarts from the persisted state.
- **Executor is serialised per patient.** Two incidents must not run
  conflicting remedies on the same patient at once.
- **Agents are short-lived and scoped to an incident.** No long-running
  "god agent". Easier to bound cost, context and blast radius.

## Probe (inside the patient)

```
HealProbe.Supervisor
├── HealProbe.Collector      (telemetry + :logger handler → batched signals)
├── HealProbe.Vitals         (periodic health checks defined by the app)
└── HealProbe.Remedies       (executes allow-listed remedies on request)
```

App integration should be roughly:

```elixir
# in the patient's application.ex
children = [
  {HealProbe,
   healer: :"healer@host",
   vitals: [MyApp.Vitals],
   remedies: [HealProbe.Remedy.RestartChild, MyApp.Remedy.ToggleFlag]}
  | rest
]
```

Remedies are modules implementing a behaviour, e.g.:

```elixir
defmodule HealProbe.Remedy do
  @callback describe() :: %{name: atom, domain: :app | :infra | :ops, level: 0..4,
                            reversibility: :reversible | :compensatable | :forward_only,
                            blast_radius: atom, description: String.t()}
  @callback validate(params :: map) :: {:ok, map} | {:error, term}
  @callback apply(params :: map) :: {:ok, undo :: term} | {:error, term}
  @callback rollback(undo :: term) :: :ok | {:error, term}
end
```

These map directly onto **Jido Actions** (schema-validated, composable), which
is a big part of why Jido is the frontrunner — see
[03-agent-frameworks.md](03-agent-frameworks.md).

## Agent tools (what an LLM agent can call)

Read-only, for the Diagnostician:

- `list_processes(sort_by: :memory | :message_queue_len | :reductions)`
- `get_process_state(pid_or_name)` — redacted
- `supervision_tree(app)`
- `recent_crashes(since)` / `recent_logs(level, since, grep)`
- `metric(name, window)` / `telemetry_summary(event, window)`
- `recent_changes(since)` — deploys, config, flags
- `read_source(module)` — the source of a module, for reasoning about a stacktrace
- `similar_incidents(text)` — knowledge base lookup

Write tools do **not** exist for agents. The Planner outputs a treatment
document that the Policy gate and Executor check and run.

## Data model (first cut)

- `patients` — id, node, capabilities, autonomy level
- `symptoms` — patient, kind, payload, fingerprint, at
- `incidents` — patient, status, severity, fingerprint, timeline
- `diagnoses` — incident, hypothesis, evidence, confidence, agent, model, cost
- `treatments` — incident, remedies[], verify, rollback, approved_by, outcome
- `runbooks` — trigger (fingerprint/pattern), treatment template, origin (human | learned), success rate
- `audit_log` — append-only, every action and every LLM call

## Console (optional, Phoenix LiveView)

- Live incident feed + incident timeline
- Approve / reject pending treatments
- Supervision tree view of each patient, coloured by health
- Runbook library, with "promote this diagnosis to a runbook"
- Cost and success dashboards per agent / model

The core works without it; approvals can also go via CLI, Slack, etc.
