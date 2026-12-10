# ADR-0008: Heal any stack; Kubernetes first, SDKs early

- Status: Proposed
- Date: 2026-12-10

## Context

Elixir is not a mainstream language, and most teams that would buy heals run
services in Go, Python, Java, TypeScript and others. The healer's language is an
implementation detail for them: they deploy it as a container or Helm chart,
like RabbitMQ (Erlang) or Kafka (JVM). What matters is whether heals can see and
fix *their* services. Details: [13-any-stack.md](../13-any-stack.md).

## Decision

1. **heals works with any stack.** The healer, policies and evals stay in Elixir and
   Rego. Patients can be written in anything.
2. **Kubernetes is the first non-BEAM target**, built in Phase 1 (see) and
   Phase 2 (act), not "later". The BEAM probe stays as the deepest integration.
3. **The probe protocol is language-neutral from Phase 1:** CloudEvents-shaped
   signals and signed treatment messages, defined in `protocol/` (protobuf),
   over gRPC with mTLS. Every probe and SDK speaks it.
4. **Probes are written in their ecosystem's language.** The Kubernetes
   operator (`heal_k8s`) is written in Go.
5. **Small SDKs come early:** Go, Python and Rust in Phase 2; TypeScript and
   Java right after, in Phase 3, once the first three have settled the API.
   An SDK lets an app register health checks and app-specific remedies with the same contract as `HealCore.Remedy`
   (describe, validate, apply, rollback).
   - SDKs **dial out** to the healer (or an in-cluster relay); apps open no
     inbound port. Treatments arrive on that stream, signed, and the SDK
     verifies them before running anything.
   - Every SDK must pass one shared **conformance suite** in `protocol/`.
6. **A polyglot playground ships with the SDKs:** `examples/polyglot-shop`, a
   few small services in different languages on a local kind cluster, each
   with injectable faults and an expected heal. It is a demo and part of the
   eval suite.

## Consequences

- The product fits the market's stacks; Elixir becomes a strength of the
  healer, not a requirement on customers.
- Without an SDK, diagnosis of a non-BEAM app relies on metrics, logs, traces
  and cluster state, and fixes are coarser (restart a pod rather than one
  subtree). SDKs close part of that gap.
- More languages to maintain. The conformance suite and a small SDK surface
  keep that manageable.
- Kubernetes auto-remediation has competitors. What sets heals apart stays the
  same: verified heals, real rollback, the policy gate, signed evidence,
  air-gapped installs.
- Supersedes the "non-BEAM later" non-goal in `00-vision.md` and reorders
  `06-roadmap.md`.
