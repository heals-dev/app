# ADR-0006: Deterministic Health Contracts with native rules + OPA/Rego

- Status: Proposed
- Date: 2026-12-10

## Context

The healer needs an authoritative definition of "known-good" per patient, and
rules for what it may do. Details in [10-known-good-and-policies.md](../10-known-good-and-policies.md).

## Decision

- Each patient has a **Health Contract**: declared state + invariants + vitals.
  Learned behaviour baselines are advisory only.
- Contracts are evaluated by a **deterministic engine**, never by an LLM.
- Native Elixir rules for vitals and BEAM checks. **OPA/Rego** for
  security/infra policies, run as a sidecar or as WebAssembly in-process (spike needed).
- Passing evaluations produce signed **Known-Good Snapshots**. The latest is the LKG.
- The healer may restore to a baseline on its own. Baseline and policy changes are
  human-approved, signed updates only.

## Consequences

- Clear, auditable answer to "why did the healer act?"
- Reuses the existing Rego ecosystem, at the cost of a second language and runtime.
- Contracts must be written or reviewed by humans. Onboarding needs good
  auto-proposal tooling so this isn't a chore.
