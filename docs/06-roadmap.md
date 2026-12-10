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

## Phase 1 — See, on any stack

- ✅ `apps/healer`: gRPC ProbeLink endpoint, sessions, triage by fingerprint, one process per incident, Postgres
- ✅ Probe protocol v1 in `protocol/` (protobuf), per `14-protocol.md`: schema, Go and Elixir code, signing, admission checks, cross-language vectors
- `apps/healer`: protocol endpoint, ingest, triage, one process per incident, incidents stored
- ✅ BEAM probe collector: crashes, supervisors giving up, telemetry rules → signals, streamed to the healer
- `probes/heal_k8s` (Go): watches pods, events and rollouts → signals
- OpenTelemetry and Alertmanager ingest
- Read-only introspection on the BEAM probe

**Demo:** a crash loop in patient zero, and a CrashLoopBackOff in a Go service on
kind, each show up as one incident with the right fingerprint.

## Phase 2 — Act: reflexes, runbooks, rollback

- Health contracts and verdicts; executor with intent log; verification; rollback; policy gate
- Kubernetes remedies: roll back a rollout, restart, scale, isolate with a NetworkPolicy, revert a ConfigMap
- OpenFeature flag remedy
- **SDKs v0: Go, Python and Rust** (vitals and remedies, dial-out, signature checks), with the conformance suite
- `examples/polyglot-shop` on kind: checkout (Go), payments (Python), notifications (TypeScript), plus patient zero

**Demo:** a bad deploy of checkout is rolled back and verified with no human;
a poison message in payments is quarantined through the Python SDK.

## Phase 3 — Agents diagnose (L3)

- Jido incident cases, Diagnostician and Planner, local-first models, cost tracking
- Eval suite over every polyglot-shop and patient-zero fault; Legion spike
- **TypeScript and Java SDKs**, right after Go, Python and Rust settle the API

## Phase 4 — Learning down the ladder

- Scribe, promote to runbook, similar-incident lookup

## Phase 5 — Console

- Incidents, timelines, approvals, supervision and cluster views, cost and eval dashboards

## Phase 6 — Surgeon (L4)

- Sandboxed patches with regression tests as pull requests; staged hot-load on the BEAM

## Later

- Linux host agent; deploy-tool, IaC, secrets and supply-chain packs; cross-service correlation
- Pack format (manifest, signature, versioning) before the first pack ships (ADR-0007)
