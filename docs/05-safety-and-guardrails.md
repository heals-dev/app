# 05 — Safety and guardrails

A self-healing system that is wrong is a self-*harming* system. These rules
are what make it acceptable to point at anything real.

## Principles

1. **The LLM never holds the scalpel.** Agents output plans (data). A
   deterministic executor validates and applies them.
2. **Closed catalogue.** Only remedies registered in the patient's probe exist.
   An agent cannot invent a new kind of action at runtime.
3. **Least privilege per role.** The Diagnostician gets read-only tools, the
   Planner gets no tools that touch the patient, the Surgeon only gets a sandbox.
4. **Every remedy is reversible or flagged.** `reversible?: false` remedies
   always need human approval.
5. **Verify, then keep.** After every treatment, a verification window checks
   vital signs; failure triggers automatic rollback and escalation.
6. **Everything is audited.** Every symptom, prompt, tool call, decision,
   approval and remedy is written to an append-only log.

## Autonomy levels (per patient, per environment)

| Mode | L0–L1 | L2 | L3 reversible | L3 irreversible | L4 patch |
|------|-------|----|----|----|----|
| `observe` | auto | suggest | suggest | suggest | off |
| `assist` (default) | auto | auto | approve | approve | approve (PR only) |
| `autopilot` | auto | auto | auto | approve | approve |

## Budgets and circuit breakers on the healer itself

- Max remedies per patient per time window
- Max LLM spend per incident and per day
- Max concurrent incidents per patient
- **Healer kill switch**: one flag drops every patient to `observe`
- If the healer's own heals fail N times in a row → it stops acting and pages a human
- Flapping detection: the same remedy applied repeatedly to the same fingerprint
  is treated as a failure, not a success

## Data handling

- Process state and logs sent to an LLM go through a **redaction** step
  (secrets, tokens, PII patterns, configurable per patient).
- The probe has an allow-list of which processes/state may be read at all.

## Prompt-injection awareness

Logs, error messages and process state are **untrusted input**: an attacker
who controls a log line could try to steer the Diagnostician. Mitigations:
tool output is clearly delimited and treated as data, agents can only choose
from the closed catalogue, and the Policy gate never trusts the agent's own
claim about risk — it uses the remedy's declared metadata.

## Code patches (L4)

- Written and tested in an isolated sandbox (separate checkout, separate node).
- Must include a regression test that reproduces the failure.
- Output is a PR or a staged hot-load. Hot-load in prod needs explicit approval
  and keeps the previous module version for instant rollback (`:code.purge` /
  old-code semantics).
