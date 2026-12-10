# afaik — design docs

**afaik** is a platform for building applications that detect,
diagnose and repair their own faults, with AI agents as part of the healing loop
and the BEAM (Elixir/OTP) as the runtime.

| Doc | What it covers |
|-----|----------------|
| [00-vision.md](00-vision.md) | What "self-healing" means here, goals, non-goals |
| [01-brainstorm.md](01-brainstorm.md) | Raw ideas, the healing ladder, failure scenarios, open questions |
| [02-architecture.md](02-architecture.md) | Components, control loop, supervision trees, data flow |
| [03-agent-frameworks.md](03-agent-frameworks.md) | Jido vs Legion vs plain OTP, and the recommendation |
| [04-monorepo-layout.md](04-monorepo-layout.md) | How the repo is organised |
| [05-safety-and-guardrails.md](05-safety-and-guardrails.md) | How we keep an agent from making things worse |
| [06-roadmap.md](06-roadmap.md) | Phased plan, milestone by milestone |
| [07-positioning.md](07-positioning.md) | What "healing" means, who it's for, how we pitch it |
| [08-licensing-and-distribution.md](08-licensing-and-distribution.md) | Open source licences, commercial edition, air-gapped delivery |
| [09-security-model.md](09-security-model.md) | AppSec / InfraSec / supply chain / OpSec healing, and securing the healer itself |
| [10-known-good-and-policies.md](10-known-good-and-policies.md) | Heal vs harden, what "known-good" is, state and action policies, the evaluation engine |
| [11-rollback.md](11-rollback.md) | Rollback: intent log, granularities, state machine, what can be undone |
| [12-evals.md](12-evals.md) | Measuring heals and agent response quality: metrics, methods, gates |
| [13-any-stack.md](13-any-stack.md) | Healing apps in any language: Kubernetes, OpenTelemetry, flags, SDKs, polyglot playground |
| [14-protocol.md](14-protocol.md) | The language-neutral probe protocol (v1 draft) |
| [adr/](adr/) | Architecture Decision Records |
| [atlas/index.html](atlas/index.html) | **Project atlas**: the visual one-page overview, published as an artifact (afaik atlas, slug `93f16646-7cd3-4423-919e-a0febb032966`). Update it when docs change. |

Status: **draft / brainstorming**. Everything here is open to change; decisions
become final only when they land as an ADR with status `Accepted`.
