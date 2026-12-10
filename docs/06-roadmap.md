# 06 — Roadmap

Each phase ends with something we can demo against `patient_zero`.

## Phase 0 — Skeleton (built, on branch `phase-0`)

- Repo layout from [04](04-monorepo-layout.md), CI, formatter, Credo
- `heal_core` signal + remedy behaviour
- `patient_zero` with 2–3 fault switches (crash loop, slow dependency, mailbox leak)
- Dev cluster script

**Demo:** patient_zero runs; faults can be toggled from IEx.

Built: `heal_core` (signal, remedy behaviour, treatment, verdict), `heal_probe`
(remedy allow-list, `restart_child`), `patient_zero` (crash loop, slow
dependency, mailbox leak, `quarantine_message`), `tools/ci.sh`, GitHub CI with
actions pinned by SHA, toolchain pinned in `.tool-versions`. A human plays the
healer: the crash loop heals with `quarantine_message` + `restart_child`.

## Phase 1 — See (Monitor)

- `heal_probe` collector: `:logger` handler, telemetry, supervisor give-up events
- Healer ingest + triage → incidents in Postgres
- Read-only introspection API on the probe

**Demo:** inject a fault, an incident appears with a sensible fingerprint.

## Phase 2 — Reflexes and runbooks (L1/L2, no LLM)

- Remedy catalogue v1: restart subtree, circuit breaker, pause queue, toggle flag
- Executor + verification window + rollback
- Policy gate with autonomy modes and budgets

**Demo:** slow-dependency fault is healed by a runbook with no LLM in the loop.

## Phase 3 — Agents diagnose (L3)

- Jido-based incident case + Diagnostician + Planner
- `jido_ai` wired to Claude; cost tracking per incident
- Evals: scenario runner that scores diagnosis accuracy and heal success
- Spike: Legion Diagnostician vs Jido Diagnostician

**Demo:** crash-loop fault with no matching runbook gets diagnosed and healed
(e.g. poison message quarantined), with a readable explanation.

## Phase 4 — Learning down the ladder

- Scribe agent writes post-incident summaries
- "Promote to runbook" from a successful L3 treatment
- Similar-incident lookup feeds the Diagnostician

**Demo:** the second time the same fault happens, it heals at L2 without an LLM.

## Phase 5 — Console

- LiveView: incident feed, timelines, approvals, supervision tree view, cost dashboard

## Phase 6 — Surgeon (L4)

- Sandbox checkout + test runner
- Patch + regression test → PR
- Staged hot-load with approval

## Later

- Pack format (manifest, signature, versioning) before the second target (ADR-0007)

- Non-BEAM patients via OpenTelemetry ingestion + HTTP remedy adapter
- Multi-patient correlation (cascading failures across services)
- Infra adapters (Kubernetes rollouts, Fly machines)
