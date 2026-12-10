# afaik

An open source, self-hosted **immune system for software and infrastructure**.
afaik notices when a system drifts from a known-good, secure state (faults,
security exposures, config or infra drift), works out why, fixes it within
policy, and proves it. It starts with cheap, deterministic fixes and escalates
to AI agents only when those run out. Agents propose; a deterministic executor
acts. Built on Elixir/OTP, designed to run air-gapped.

**Status: Phase 1 in progress: protocol and healer ingest done.** Design docs are in [`docs/`](docs/README.md).

## Repository

| Path | What it is |
|------|------------|
| `libs/heal_core` | Shared types: signals, the remedy behaviour, treatments, verdicts. No runtime deps. |
| `libs/heal_probe` | The thin probe a patient embeds. Phase 0: the remedy allow-list and local remedy runs. |
| `libs/heal_protocol` | The probe protocol for Elixir: generated messages, conversions, Ed25519 signing, admission checks. |
| `protocol/` | The language-neutral probe protocol: `.proto` schema, generated Go code, shared conformance vectors. |
| `patients/patient_zero` | Playground patient with fault switches (crash loop, slow dependency, mailbox leak). |
| `tools/` | `ci.sh` (the CI checks, locally) and `dev/` scripts. |
| `docs/` | Vision, architecture, security model, ADRs, and the project atlas. |

`apps/healer` is the healer: it receives probe streams over gRPC and turns signals into incidents in Postgres. Dependencies only point
one way: patients → `heal_probe` → `heal_core`; the healer never ships inside a patient.

## Getting started

Erlang and Elixir versions are pinned in `.tool-versions`. With [mise](https://mise.jdx.dev):

```sh
mise install
docker compose -f tools/dev/compose.yml up -d   # Postgres for the healer
tools/ci.sh                  # format, compile, credo and tests for every project
tools/dev/patient_zero.sh    # patient_zero in IEx, with background traffic
```

In IEx:

```elixir
PatientZero.status()
PatientZero.Faults.inject(:crash_loop)       # OTP restarts the worker, then gives up
PatientZero.status()                          # orders_running: false, queue growing
HealProbe.run(:quarantine_message)
HealProbe.run(:restart_child, %{supervisor: PatientZero.Supervisor, child: PatientZero.Orders.Supervisor})
PatientZero.status()                          # healed
```

In Phase 0 a human plays the healer. Later phases detect, decide and apply those
same remedies automatically, inside the guardrails in `docs/05-safety-and-guardrails.md`.
