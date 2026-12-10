# 01 — Brainstorm

Raw thinking. Not decisions — see `adr/` for those.

## The healing ladder

Always try the cheapest, most predictable rung first. Only climb when the rung
below failed or does not apply.

| Level | Name | Who decides | Example | Latency |
|-------|------|-------------|---------|---------|
| **L0** | OTP restart | Supervisor | GenServer crashes, gets restarted | µs–ms |
| **L1** | Reflex | Deterministic rule | Error rate > 20% on `PaymentClient` → open circuit breaker | ms |
| **L2** | Runbook | Rule picks a known playbook | DB pool exhausted → shrink batch size, raise pool, drain queue | s |
| **L3** | Agent diagnosis | LLM agent investigates, picks remedies from the catalogue | "Why does `OrderWorker` crash-loop since 14:02?" → reads state, logs, recent deploys → rolls back flag | s–min |
| **L4** | Agent patch | Agent writes a code/config change, tests it in a sandbox, proposes it | Crash on `nil` in a parser → patch + regression test → PR or hot-load after approval | min–h |

Two important properties:

- **Every rung leaves knowledge for the rung below.** An L3 diagnosis that
  worked becomes an L2 runbook; a repeated L2 runbook becomes an L1 reflex.
  The system gets cheaper over time. This "learning down the ladder" is the
  most interesting idea in the project.
- **Every rung can escalate to a human.** Escalation is just another remedy.

## Classic model to borrow: MAPE-K

IBM's autonomic computing loop: **M**onitor, **A**nalyse, **P**lan,
**E**xecute over shared **K**nowledge. It maps well onto OTP processes:

- Monitor → telemetry handlers, `:logger` handler, health probes
- Analyse → correlator + diagnostic agent
- Plan → planner agent / runbook engine
- Execute → remedy executor (the only thing allowed to touch the patient)
- Knowledge → incident store, runbook library, past diagnoses (vector search later)

## Symptom sources on the BEAM

- `:logger` handler catching crash reports / `SASL` supervisor reports
- Supervisor `max_restarts` exceeded (the "OTP gave up" signal — key trigger for L2+)
- `:telemetry` events: Phoenix, Ecto, Oban, Finch, Broadway all emit them
- Process health: message queue length, reductions, memory (`:recon`)
- Scheduler utilisation, ETS table sizes, atom count, port count
- Synthetic health checks (HTTP probes, domain checks: "can we place an order?")
- External: deploy events, feature-flag changes, dependency status pages

## Remedy catalogue ideas

Process level: restart child, restart subtree, kill runaway process,
`:sys.replace_state` (dangerous), trigger GC, hibernate.

App level: open/close circuit breaker, toggle feature flag, change rate limit,
resize pool, pause/resume Oban queue, drain Broadway pipeline, clear cache,
reload runtime config.

Code level: hot-load a previous module version, hot-load a patched module,
open a PR, trigger a redeploy / rollback.

Meta: page a human, ask for approval, add a note to the incident, write a runbook.

## Failure scenarios for the playground ("patient zero")

A small sample app with switches to inject faults:

1. Crash loop: a worker crashes on a poison message forever
2. Slow dependency: an HTTP client starts timing out
3. Resource leak: a process mailbox grows without bound
4. Bad config: a runtime config value gets set to something invalid
5. Bad deploy: a new module version raises on a certain input
6. Cascading failure: one failing dependency backs up three others
7. Data drift: an upstream API changes a field shape

Each scenario has an expected "correct" heal, so the playground doubles as an
**eval suite** for the agents.

## Agent roles (first guess)

| Agent | Job | Can act? |
|-------|-----|----------|
| **Triage** | Turns symptoms into incidents, dedupes, sets severity | No |
| **Diagnostician** | Investigates using read-only tools, produces a diagnosis with evidence | No (read-only) |
| **Planner** | Chooses a treatment from the catalogue, defines verification + rollback | No |
| **Surgeon** | Writes code patches in a sandbox, runs tests (L4 only) | Sandbox only |
| **Executor** | Not an LLM. Deterministic process that applies approved remedies | Yes |
| **Scribe** | Writes the post-incident summary and proposes new runbooks | No |

Key principle: **the LLM never holds the scalpel directly.** Agents produce
plans; a deterministic executor validates and runs them.

## Open questions

- In-process (healer as a library in the patient) vs out-of-process (healer node)?
  Probably both: a thin **probe** library inside, the brain outside. See architecture.
- How do we verify a heal actually worked? Need a "vital signs" definition per app.
- How much autonomy by default? Proposal: L0–L2 autonomous, L3 autonomous for
  reversible remedies only, L4 always needs approval.
- Which LLM provider abstraction? (jido_ai / req_llm / direct API.)
- Where does knowledge live? Postgres first; vectors later if needed.
- Do we want deterministic replay of incidents for testing the agents? (Yes, probably.)
- Can we heal non-Elixir apps through OpenTelemetry + a generic adapter later?
- A restart can't be undone (process state is lost), so `restart_child` is
  `:forward_only`. But the safety doc says forward-only remedies always need
  approval. Policy probably needs a carve-out: forward-only with a small blast
  radius (one process or subtree) may run automatically at L0–L1. Decide in Phase 2.
