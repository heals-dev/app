# 04 — Monorepo layout

## Proposal: "poncho" style, not an umbrella

Separate Mix projects in one repo, linked with `path:` dependencies, instead of
an Elixir umbrella.

Why: the patient apps and the healer **must not** share a release, config or
dependency lock. They are different systems that happen to live in one repo.
An umbrella pushes them toward one shared config and one release, which is
exactly the shared fate we are designing against. Ponchos keep each project
independently buildable and releasable.

```
afaik/
├── docs/                      ← you are here
│   └── adr/
├── libs/
│   └── heal_core/             shared types, domain-agnostic
├── probes/                    by WHERE they run (ADR-0007)
│   ├── heal_probe/            inside a BEAM app (today: libs/heal_probe)
│   ├── heal_host/             Linux host agent            (later)
│   └── heal_k8s/              Kubernetes operator, in Go   (Phase 1)
├── packs/                     by WHAT they know: detectors, remedies, policies, runbooks, evals
│   ├── pack_beam/             crash loops, mailboxes, restarts, hot code (later)
│   ├── pack_k8s/              pod policy, rollout undo, quarantine        (later)
│   ├── pack_supply_chain/     SBOM, signatures, advisories                (later)
│   └── pack_secrets/          Vault rotation and revocation               (later)
├── protocol/                probe protocol v1: protobuf, conformance suite (ADR-0008)
├── sdks/                    go/, python/, typescript/, java/, rust/ (ADR-0008)
├── examples/
│   └── polyglot-shop/         Go, Python and TypeScript services on kind, with faults
├── apps/
│   ├── healer/                the healer node, domain-agnostic
│   └── healer_web/            optional Phoenix LiveView console
├── patients/
│   └── patient_zero/          playground app with fault-injection switches
├── evals/                     scenario runner: inject fault → expect heal → score agents
└── tools/                     ci.sh, dev scripts
```

App, infra and ops are **tags** (`domain:` on every remedy, later on
policies), not folders. `probes/` and `packs/` appear when the second target
arrives; until then `heal_probe` stays under `libs/`.

Dependency direction (must stay one-way):

```
heal_core  ←  heal_probe  ←  patients/*
heal_core  ←  healer      ←  healer_web
heal_core  ←  evals  → (starts healer + patients)
```

`heal_probe` must never depend on `healer`, and patients must never depend on
`healer`. If that rule breaks, the shared-fate argument breaks.

## Dev loop

- `tools/dev_cluster` starts `healer@127.0.0.1` and `patient_zero@127.0.0.1`
  with a shared cookie.
- `mix test` in each project; `evals/` runs end-to-end scenarios.
- A single CI workflow with a matrix over the projects.

## Alternative kept in mind

If the poncho overhead annoys us early on, start with a single `healer` project
that contains a `Patient.Zero` namespace in `test/support` or a dev-only
application, and split later. The probe should still be its own project from day one.
