# ADR-0003: Poncho-style monorepo instead of an umbrella

- Status: Proposed
- Date: 2026-12-10

## Context

The repo holds the healer, a probe library, and sample patient apps. Healer and
patients must not share fate (config, release, dependency lock).

## Decision

Separate Mix projects under `libs/`, `apps/`, `patients/`, `evals/`, linked
with `path:` dependencies. No umbrella. See [04-monorepo-layout.md](../04-monorepo-layout.md).

## Consequences

- Each project is built, tested and released on its own.
- Slightly more boilerplate (per-project config, CI matrix).
- Dependency direction (`patients → heal_probe → heal_core ← healer`) must be
  enforced in review / CI.
