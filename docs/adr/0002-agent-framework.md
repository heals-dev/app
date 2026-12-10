# ADR-0002: Jido as the agent backbone, Legion as a diagnosis spike

- Status: Proposed
- Date: 2026-12-10

## Context

Options considered (details in [03-agent-frameworks.md](../03-agent-frameworks.md)):
Jido, Legion, plain OTP with a hand-rolled LLM loop.

## Decision

- Use **Jido** (`jido`, `jido_action`, `jido_signal`, `jido_ai`) for incident
  agents, actions and signals in the healer.
- Wrap agents behind our own `Healer.Agent` behaviour so a single agent can be
  swapped for another implementation.
- Run a time-boxed **Legion spike** for the Diagnostician in Phase 3 and decide
  from eval results.
- Keep `heal_probe` free of any agent-framework dependency.

## Consequences

- Jido's actions/directives line up with our "agents plan, executor acts" rule.
- We depend on a fast-moving ecosystem; pin versions and keep the wrapper thin.
- If Legion wins diagnosis, the healer runs two agent runtimes; the wrapper makes that manageable.
