# 13 — Healing any stack

The heals healer is written in Elixir. The systems it heals can be written in
anything. Customers run heals as a container or Helm chart next to their own
services; they never write Elixir. Decision: [ADR-0008](adr/0008-any-stack-kubernetes-first.md).

## Where heals plugs in

| Where it plugs in | Signals it sees | Fixes it can apply | When |
|---|---|---|---|
| **Kubernetes** (an operator in the cluster) | Crash loops, out-of-memory kills, failing probes, events, rollout status | Roll back a deployment, restart or scale, isolate a pod with a NetworkPolicy, revert a ConfigMap | Phase 1 (see), Phase 2 (act) |
| **OpenTelemetry / Prometheus** (data you already collect) | Error rates, latency, traces, logs, alerts forwarded from Alertmanager | None directly; this is how it sees any app, whatever the language | Phase 1 |
| **Feature flags** (the OpenFeature standard) | Flag changes that happened right before a problem | Turn a flag off: an in-app fix that needs no SDK | Phase 2 |
| **SDKs** (Go, Python, Rust, then TypeScript, Java) | App-specific health checks | App-specific fixes such as quarantining a message, under the same remedy contract | Go, Python and Rust in Phase 2; TypeScript and Java right after, in Phase 3 |
| **Deploy and infra tools** (Argo CD, CI, Vault, cloud APIs) | Recent deploys, drift, leaked or expiring credentials | Roll back a release, freeze a pipeline, rotate a secret | Later |
| **Linux host agent** | systemd, Docker, journald | Restart a service, downgrade a package, change firewall rules | Later |
| **BEAM probe** (Elixir and Erlang apps) | Everything above, plus process state, mailboxes, supervisors | Restart one subtree, hot-load the previous module version | Phase 0 (allow-list) onward |

## What changes for non-BEAM apps

- **Depth.** Without an SDK, heals can't read process state inside a Java or Go
  app. Diagnosis uses metrics, logs, traces and cluster state.
- **Granularity.** Fixes are coarser: restart a pod rather than one supervision
  subtree. SDK remedies close part of that gap.
- **Same safety.** Policies, the gate, rollback, verification and evidence work
  the same for every stack.

## The protocol

Language-neutral, defined once in `protocol/` (protobuf), and used by every probe and SDK:

- **Signals out:** CloudEvents-shaped, with the same fields and fingerprint
  rules as `HealCore.Signal`.
- **Treatments in:** signed by the healer, with an expiry, for one remedy the
  app registered. The receiver verifies the signature and freshness, runs
  `validate` then `apply`, and reports the result and undo token.
- **Transport:** gRPC over mTLS. Plain distributed Erlang only in local BEAM development.

## SDKs

An SDK is small on purpose. It lets an app:

1. Register **health checks** (vitals) that feed the health contract.
2. Register **remedies** with the same contract as `HealCore.Remedy`:
   describe, validate, apply, rollback, with domain, level, reversibility and
   blast radius declared up front.
3. **Dial out** to the healer or an in-cluster relay. The app opens no inbound
   port; treatments arrive over that stream and are verified before anything runs.

Sketch (Go):

```go
probe := heals.New(heals.Config{Patient: "checkout", Healer: "heals-relay:7443"})

probe.Vital("db_pool", func(ctx context.Context) heals.Health {
    return heals.Healthy()
})

probe.Remedy(heals.Remedy{
    Name: "quarantine_message", Domain: heals.App, Level: 2,
    Reversibility: heals.Reversible, BlastRadius: heals.Process,
    Description: "Move the head of the orders queue to the dead-letter queue.",
    Apply:    func(ctx context.Context, p heals.Params) (heals.Undo, error) { return orders.QuarantineHead(ctx) },
    Rollback: func(ctx context.Context, u heals.Undo) error { return orders.Restore(ctx, u) },
})

probe.Start(ctx)
```

Every SDK passes one shared **conformance suite** in `protocol/`: signature
checks, expiry, unknown remedies refused, validate before apply, errors
passed through, rollback semantics.

## Polyglot playground

`examples/polyglot-shop` runs on a local kind cluster with `patient_zero`:

| Service | Language | Injectable faults | Expected heal |
|---|---|---|---|
| `checkout` | Go (SDK) | Bad deploy that panics on one input; slow database | Roll back the rollout; open a circuit |
| `payments` | Python (SDK) | Poison message; slow provider | Quarantine the message; turn the provider flag off |
| `notifications` | TypeScript (no SDK at first) | Memory leak, out-of-memory kills | Restart, then scale; later an SDK remedy |
| `patient_zero` | Elixir (BEAM probe) | Crash loop, slow dependency, mailbox leak | As today |

Each fault is also an eval scenario (`12-evals.md`).

## Repository additions

```
protocol/            protobuf definitions, CloudEvents mapping, conformance suite
probes/heal_k8s/     Kubernetes operator (Go)
sdks/go/  sdks/python/  sdks/typescript/  sdks/java/  sdks/rust/
examples/polyglot-shop/
```
