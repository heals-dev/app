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
self-heal/
├── docs/                      ← you are here
│   └── adr/
├── libs/
│   ├── heal_probe/            thin library embedded in patients (no LLM, few deps)
│   └── heal_core/             shared types: signals, remedy behaviour, treatment schema
├── apps/
│   ├── healer/                the healer node: triage, incidents, agents, policy, executor
│   └── healer_web/            optional Phoenix LiveView console (could live inside healer at first)
├── patients/
│   ├── patient_zero/          playground app with fault-injection switches
│   └── ...                    more sample patients later (Phoenix app, Broadway pipeline…)
├── evals/                     scenario runner: inject fault → expect heal → score agents
├── tools/                     scripts, dev cluster setup, docker-compose (Postgres)
├── mix.exs?                   optional root alias project for `mix test.all`, formatting, CI
└── README.md
```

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
