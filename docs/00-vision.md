# 00 — Vision

## One-liner

An open source, self-hosted **immune system for software and infrastructure**.
It notices when systems drift from a known-good, secure state (faults,
security exposures, config/infra drift), figures out why, fixes them, and
proves it. It starts with cheap, deterministic fixes and escalates to AI agents
only when those run out, always inside guardrails, always leaving an audit
trail, and able to run fully air-gapped.

See [07-positioning.md](07-positioning.md) for what "healing" means and how we pitch it.

## Why Elixir / the BEAM

The BEAM already does the bottom rung of self-healing better than anything else:

- **Supervisors** restart crashed processes in a known-good state ("let it crash").
- **Process isolation** keeps one fault from corrupting the rest of the system.
- **Introspection** is built in: `:sys.get_state`, `Process.info`, `:recon`,
  `:observer`, `:telemetry`, `:logger` handlers. An agent can *look inside* a
  running system without extra instrumentation.
- **Hot code loading** lets you replace a module in a running node.
- **Distribution** lets a separate "healer" node watch and act on a target node
  without sharing its fate.

What OTP does *not* do: it does not learn, does not diagnose root causes, and
cannot fix a bug that crashes the process every time it restarts (the supervisor
just gives up after `max_restarts`). That gap is where this project lives.

## Goals

1. **A healing control loop** (monitor → analyse → plan → execute) that runs
   beside or inside an Elixir application.
2. **A ladder of remedies**, from OTP restarts through deterministic runbooks
   to agent-driven diagnosis and, eventually, agent-proposed code changes.
3. **Agents as first-class, supervised OTP citizens**, not a Python sidecar.
4. **Safety by construction**: agents can only take actions from a typed,
   validated catalogue; every action has a blast radius, a budget and a rollback.
5. **Works headless.** A UI (Phoenix LiveView) is a nice-to-have for watching and
   approving, not a requirement. The core is a library plus a node.
6. **A playground**: sample "patient" apps with injectable faults so we can
   prove each healing level works.

## Non-goals (for now)

- Replacing Kubernetes, Nomad, SIEMs or scanners. We *use* them as symptom
  sources and remedy targets through adapters.
- Healing non-BEAM apps and infra on day one. The BEAM is the deepest
  integration and the first showcase. Linux host, Kubernetes, IaC and
  supply-chain adapters follow (see [09-security-model.md](09-security-model.md)).
- Being a SaaS. Self-hosted and air-gap capable first, always.
- Fully autonomous code changes in production. Code patches stay behind human
  approval until we trust the system.

## Vocabulary

| Term | Meaning |
|------|---------|
| **Patient** | The application being healed |
| **Healer** | The system doing the healing (this project) |
| **Symptom** | A raw signal: crash report, telemetry spike, failed health check, log pattern |
| **Incident** | One or more correlated symptoms the healer treats as one problem |
| **Diagnosis** | A hypothesis about the cause, with evidence and confidence |
| **Remedy** | A typed, validated action (restart, open circuit, rollback config, patch…) |
| **Treatment** | A plan: ordered remedies plus a verification step and a rollback |
| **Ladder level** | How heavy the remedy is (L0 restart … L4 code patch) |
