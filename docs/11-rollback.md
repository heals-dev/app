# 11 — Rollback

A heal is only as safe as its way back. A rollback that has never been tested
doesn't count as a rollback.

## Principles

1. **Intent before action.** The executor writes the undo plan to the
   write-ahead intent log *before* applying a remedy. A healer crash mid-treatment
   can always be resumed or reversed.
2. **Three granularities, smallest first.**
   - **Remedy undo**: each remedy's own `rollback/1` with the undo token from `apply/1`.
   - **Treatment compensation**: undo the applied remedies in reverse order (saga style).
   - **Restore to Last Known Good**: put the release, config, flags and infra
     back to the latest signed Known-Good Snapshot
     ([10](10-known-good-and-policies.md)).
3. **Every remedy declares its reversibility**:
   `reversible` (true undo) · `compensatable` (a different action restores
   the effect) · `forward_only` (can't be undone, e.g. revoking a leaked
   credential). Forward-only remedies always need approval and a stated "next state".
4. **Rollback is pre-approved, within budget.** Returning to a signed LKG is the
   safest move the healer has, so it's allowed in `assist` mode without waiting
   for a human. Budgets and flapping limits still apply.
5. **Evidence first.** For `violated` (security) verdicts, capture forensics
   before any rollback that destroys state (restart, redeploy, wipe).
6. **Rollback can fail too.** A failed rollback moves the patient to `frozen`:
   no more automated actions, page a human, keep everything as it is for inspection.
7. **Rehearse.** The evals suite runs rollback drills continuously. Every
   remedy's rollback path is exercised in CI and in scheduled game days.

## Treatment state machine

```
planned → intent_logged → applying → applied → verifying ─┬─► kept (healthy for settle window → new snapshot)
                              │                            │
                              └─ apply error ──────────────┴─► rolling_back ─┬─► rolled_back → escalate one rung
                                                                             └─► rollback_failed → frozen (page)
```

## What can be rolled back, and how

| Layer | Mechanism | Notes |
|-------|-----------|-------|
| BEAM module | Hot-load the previous version (the BEAM keeps old + current) | Instant. Only for patch-level, state-compatible changes. |
| Release | Previous release from the artifact store (or a relup) | Must match the snapshot's signed digest. |
| Runtime config / flags | Restore values from the snapshot | Cheapest and most common. |
| Process state | Restart from a clean init. Never "restore" arbitrary state. | `:sys.replace_state` is not a rollback tool. |
| Infra (IaC) | Re-apply the snapshot's IaC revision | Plan diff shown and recorded first. |
| Secrets | Forward-only: rotate again or keep the old key during a grace period | You can't un-leak a secret. |
| Database schema / data | Not rolled back by the healer. Requires expand/contract migrations so that the previous release still runs on the current schema. | A rule for patients, checked by policy. |

## Guardrails

- Flapping guard: apply → rollback → apply on the same fingerprint counts as a
  failure and stops automation for that fingerprint.
- Dry-run diff for every rollback: what changes, on which patients, at what
  blast radius. Recorded in the evidence trail.
- Rollbacks are serialised per patient, like every other remedy.
