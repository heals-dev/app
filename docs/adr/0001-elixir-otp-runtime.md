# ADR-0001: Elixir/OTP as the runtime for healer and first patients

- Status: Proposed
- Date: 2026-12-10

## Context

We want applications that detect, diagnose and fix their own faults, with AI
agents in the loop. The runtime needs strong fault isolation, built-in restart
semantics, deep live introspection and the ability to change code at runtime.

## Decision

Build the healer and the first patient apps in Elixir on the BEAM. Use OTP
supervision as healing level L0, and build higher levels on top of it.
Run the healer on a separate node from the patient.

## Consequences

- We get restarts, isolation, introspection, distribution and hot code loading for free.
- Non-BEAM patients need an adapter later (OpenTelemetry + HTTP remedies).
- Smaller hiring/contributor pool than Python/TS; AI-agent libraries are younger.
