# 07 — Positioning: what "healing" means and how we talk about it

Draft. This is the pitch, not the spec.

## What "healing" means here

> **Healing = returning a system to a known-good, verified, secure state after
> it drifts away from it, and proving that it did.**

"Drift" covers three kinds of problem that today are handled by three different teams:

| Drift | Example | Healing looks like |
|-------|---------|--------------------|
| **Fault** (reliability) | Crash loop, leak, slow dependency, bad deploy | Restart, circuit-break, quarantine, roll back |
| **Exposure** (security) | Leaked secret, vulnerable dependency, expiring cert, open port, suspicious process | Rotate, patch, renew, close, contain/isolate |
| **Divergence** (config / infra) | Manual hotfix on a box, Terraform drift, wrong IAM policy, disabled audit log | Reconcile back to the declared state |

"Known-good" is defined by a per-system Health Contract, not by guesswork. The
healer **restores** the baseline on its own and only **proposes** improvements
(heal vs harden). See [10-known-good-and-policies.md](10-known-good-and-policies.md).

Most tools pick one column. Treating all three as **the same loop** (detect →
diagnose → treat → verify → remember) is the core idea.

Every heal produces **evidence**: what was wrong, why we think so, what was
done, who or what approved it, and proof that vital signs recovered. For a
security buyer, that evidence trail is worth as much as the fix.

## The metaphor: an immune system, not a robot doctor

It maps cleanly onto the architecture and makes the security angle obvious:

| Immune system | afaik |
|---------------|-----------|
| Skin, barriers | Hardened defaults, least-privilege probe |
| Innate immunity (fast, fixed) | L0 OTP restarts, L1 reflexes |
| Adaptive immunity (slow, learns) | L3 agents diagnosing new problems |
| Immunological memory | Learned runbooks: second infection heals at L2, no LLM |
| Autoimmune disease | The healer harming the patient → guardrails, budgets, kill switch |
| Quarantine | Isolating a process, node, pod or credential |

## Who it's for

Teams that **cannot or will not send telemetry to a SaaS**:

- Regulated industries (finance, health, public sector, defence)
- Air-gapped or classified networks, OT/industrial, on-prem critical infrastructure
- Security-conscious companies that don't want an AI vendor with write access
  to production
- Elixir/BEAM shops first (deepest integration), anyone with Kubernetes/Linux next

## What we'd say it's really good at

1. **Runs fully offline.** Self-hosted, air-gap installable, local LLMs, no phone-home, offline licence files.
2. **The AI can't go rogue.** Agents only propose; a deterministic, policy-checked executor acts from a closed, signed catalogue of remedies.
3. **Every action is evidence.** Tamper-evident audit log of every signal, prompt, decision, approval and change. Maps onto compliance controls (incident handling, change management).
4. **Gets cheaper and faster over time.** Successful AI diagnoses become deterministic runbooks: the immune memory.
5. **Built on the BEAM.** The healer itself is fault-tolerant: supervised, isolated, hot-upgradable. A healer that crashes is worse than none.
6. **Open source core.** You can read every line of the thing that holds the keys.

## Tagline candidates

- **"Self-healing for any stack, built on the BEAM."** (lead, ADR-0008)

- "An immune system for your infrastructure."
- "Self-healing for systems that can't phone home."
- "Detect, contain, heal, prove. Offline."
- "Autonomous remediation you can audit."

## Scope: app, infra, security

- **AppSec**: vulnerable dependency → patch PR with tests; secret found in a
  log/repo → rotate + revoke; runtime anomaly in a process → isolate it.
- **InfraSec**: config/IaC drift → reconcile; exposed port, weak TLS, expired
  cert → fix; a Kubernetes workload breaking policy → contain it.
- **OpSec / the healer itself**: the healer is the most privileged system in
  the estate, so its own security is a headline feature, not an afterthought
  (see [05-safety-and-guardrails.md](05-safety-and-guardrails.md)).

Order matters: the BEAM depth is the showcase, but the market is polyglot.
The **brain** is Elixir; the **patients** can be anything, reached through
probes and adapters (BEAM probe, Linux host agent, Kubernetes operator,
Terraform/OpenTofu, Vault, cert managers, OpenTelemetry ingest).

## Neighbours (to study, not copy)

- Runbook automation: Rundeck, StackStorm
- Runtime security detection: Falco, Tetragon
- Open source XDR with "active response": Wazuh
- Kubernetes troubleshooting/remediation: Robusta, Komodor
- AIOps / auto-remediation SaaS vendors

The gap we aim at: **detection + AI diagnosis + guarded remediation + evidence,
self-hosted and offline, in one open loop.**
