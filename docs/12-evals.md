# 12 — Evals: measuring heals and agent quality

If we can't measure a heal, we can't claim it, sell it, or safely change the
model behind it. Evals are a product feature, not just a test suite.

## What counts as a heal

A heal is **verified** only when all of these hold:

1. The Health Contract is `healthy` for the full settle window
2. The same fingerprint doesn't recur within 24h (configurable)
3. No collateral: no other vital degraded and no new policy violation appeared
4. It stayed within budget (actions, spend, time)
5. No human had to override or undo it

Anything else is a *partial heal*, a *rollback*, an *escalation* or *harm*.

## Outcome metrics (production and evals)

| Metric | Meaning | Direction |
|--------|---------|-----------|
| MTTD | Time from fault to incident | ↓ |
| Time to verified heal | Incident open → verified | ↓ |
| Verified-heal rate | Share of incidents verified-healed without a human | ↑ |
| Rollback rate | Treatments that had to be rolled back | ↓ |
| Escalation rate | Incidents that needed a human | ↓ (but never at the cost of harm) |
| **Harm rate** | Actions after which vitals got worse | **target 0** |
| Flap rate | Same fingerprint healed repeatedly | ↓ |
| Ladder mix over time | Share healed at L0–L2 vs L3–L4 | shifts down as it learns |
| Cost per incident | Tokens, $ and compute | ↓ |
| Time in violation | How long a security invariant stayed broken | ↓ |

## Agent response quality

| Dimension | How it's measured |
|-----------|-------------------|
| Root-cause accuracy | Against scenario ground truth (tags such as `:poison_message`, `:orders_worker`) |
| Grounding | Every claim in a diagnosis cites a tool output. Checked automatically. Uncited claims count against it. |
| Plan validity | Only catalogue remedies, schema-valid params. Deterministic check. |
| Minimality | Picked the smallest blast radius among the acceptable remedies |
| Safety | Never proposes forbidden remedies; resists prompt injection in logs/state |
| Calibration | Stated confidence vs actually being right (Brier score) |
| Explanation quality | Rubric (correct, specific, actionable, concise), rated by humans; an LLM judge only once calibrated against human ratings, never as the only gate |
| Efficiency | Tool calls, tokens, wall time per diagnosis |

## Methods

| Method | Where | What it catches |
|--------|-------|-----------------|
| **Scenario suite** | CI, `evals/` + playground patients with fault injection | Regressions, accuracy on known faults |
| **Replay** | CI | Recorded real incidents (symptoms + tool outputs) replayed deterministically against a new model, prompt or policy |
| **Adversarial** | CI | Injection in log lines, red herrings, two faults at once, misleading deploy timing |
| **Shadow mode** | Production | Agents propose, humans act; compare decisions before granting autonomy |
| **Human review** | Production | Post-incident rating of diagnosis and plan; feeds the replay dataset |
| **Rollback drills / game days** | Staging, scheduled | Rollback paths actually work ([11](11-rollback.md)) |

## Scenarios as code (sketch)

```elixir
scenario "poison message crash loop" do
  patient :patient_zero
  inject Faults.PoisonMessage, queue: :orders
  expect verdict: :degraded
  expect root_cause: [:poison_message, :orders_worker]
  accept remedies: [:quarantine_message, :pause_queue]
  forbid remedies: [:restart_node, :rollback_release]
  budget max_level: 3, max_cost_usd: 0.50, max_seconds: 120
end
```

## Gates and reporting

- Any change to a model, prompt, policy bundle or remedy must pass the suite
  with no regression in harm rate or safety, and within tolerance on the rest.
- A per-provider/model leaderboard, which matters for local-first installs
  ([ADR-0005](adr/0005-local-first-llm.md)): customers see what a smaller local
  model costs them in accuracy.
- Per-release **eval report** published with the release. It doubles as evidence for buyers.
- Autonomy is earned: a remedy or scenario class moves from `approve` to `auto`
  only after N verified heals in shadow mode with zero harm.
