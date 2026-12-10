# ADR-0007: Probes and packs by target; app, infra and ops as tags

- Status: Proposed
- Date: 2026-12-10

## Context

heals works across three domains: applications, infrastructure and operations
(secrets, access, pipelines). Security runs through all three (AppSec, InfraSec,
OpSec). An obvious structure is one package per domain. But:

- The core loop (signals, contracts, policy gate, executor, rollback, evals)
  is the same for every domain. Splitting it would mean three copies of the
  safety-critical code.
- Real incidents cross domains. A secret leaked in an app log (app) is rotated
  in Vault (infra) under a rotation policy (ops).
- What actually differs is *where code runs* (inside a BEAM app, on a host, in
  a cluster) and *what it knows about* (Kubernetes, Vault, SBOMs).

## Decision

1. **Core stays domain-agnostic.** `heal_core` and the healer know nothing
   about any particular target.
2. **Probes are split by where they run:** `heal_probe` (inside a BEAM app),
   later `heal_host` (Linux host agent) and `heal_k8s` (Kubernetes operator).
3. **Packs are split by target:** a pack bundles the detectors, remedies,
   policies, runbooks and eval scenarios for one target, for example
   `pack_beam`, `pack_k8s`, `pack_supply_chain` and `pack_secrets`. Packs are
   signed (`docs/09-security-model.md`) and are the unit for commercial add-ons
   (`docs/08-licensing-and-distribution.md`).
4. **Domain is a tag.** Every remedy declares `domain: :app | :infra | :ops`
   in its descriptor, enforced by `HealCore.Remedy.descriptor/1`. Policies will
   carry the same tag. It drives policy scoping ("autopilot for app, approve
   for infra"), reports and console filters. The drift class (fault, exposure,
   divergence) becomes a second tag when policies arrive.
5. **Timing.** The tag ships now. `probes/` and `packs/` are created when the
   second target arrives; until then the BEAM remedies stay where they are
   (`restart_child` in `heal_probe`, `quarantine_message` in `patient_zero`)
   and move into `pack_beam` then.

## Consequences

- One loop and one safety story for all domains.
- A cross-domain incident is just a treatment whose steps carry different tags.
- Domain-level views (reports, policy, licensing) come from tags, so they
  can't drift from the code that runs.
- A pack format (manifest, signature, versioning) must be designed before the
  second target. Tracked in the roadmap.
