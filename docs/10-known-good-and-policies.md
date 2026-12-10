# 10 — Known-good state and policies

Two questions this doc answers:

1. Is this only *healing* (restore), or also *improving* the app?
2. What decides that a system is in a "known-good" state at all?

## 1. Heal vs harden

Healing is **restoring** a system to its baseline. It doesn't make the app
better on its own initiative.

But some fixes can't be a restore: patching a newly disclosed CVE has no
"previous good version" to return to, because the baseline itself turned out
to be bad. So there are two motions, with different rules:

| | **Heal** | **Harden** |
|---|---|---|
| Direction | Back to the baseline | Moves the baseline forward |
| Examples | Restart, roll back, reconcile IaC drift, rotate leaked secret, re-enable audit log | Upgrade a vulnerable dep, tighten IAM, add a missing policy, fix the bug behind a crash loop |
| Who decides | The healer, within policy | Always a human-approved change (PR / signed baseline update) |
| Speed | Seconds–minutes | Hours–days, through normal change management |
| Autonomy | Can be autonomous | Never autonomous: the healer *proposes*, humans *accept* |

Rule: **the healer may restore the baseline on its own. It may only propose
changes to the baseline.** In the meantime, it can apply a temporary
*mitigation* (feature off, block, isolate) that is itself reversible and
expires.

The healer does improve *itself* over time: learned runbooks make it faster
and cheaper. The app improves only through approved harden proposals.

## 2. What "known-good" is made of

Known-good is not a feeling or an anomaly score. It's the result of
evaluating a **Health Contract** for each patient against observed state:

```
known_good? =  conforms(observed, declared_state)      # what SHOULD be there
            AND all(invariants hold)                    # what MUST be true
            AND vitals within SLO for a settle window   # is it actually working
            # learned "normal" behaviour is a hint, never a verdict
```

### The four inputs

| Input | What it is | Sources | Authority |
|-------|-----------|---------|-----------|
| **Declared state** | The intended configuration | Signed release manifest (image digest, `mix.lock`/SBOM), runtime config, IaC (OpenTofu/K8s), feature flags | Authoritative |
| **Invariants** | Rules that must always hold | Security & compliance policies (below) | Authoritative |
| **Vitals** | Is it working for users | SLOs, health checks, synthetic transactions | Authoritative |
| **Learned normal** | Statistical baseline of behaviour | Telemetry history | **Advisory only**: raises symptoms, never defines good |

Learned normal is advisory on purpose. An attacker who has been inside for a
month is "normal" to a statistical model, so it can never be the source of truth.

### The baseline is an attested artifact

Every time a patient passes the contract for its full settle window, the
healer records a **Known-Good Snapshot**:

```
KnownGoodSnapshot
  patient, version
  release:   artifact digests + signatures + SBOM digest
  config:    hash of runtime config + flags
  infra:     hash of reconciled IaC state
  policies:  policy bundle version that was evaluated
  vitals:    SLO results over the window
  signed_by: healer key (+ CI attestation for the release)
```

That gives three useful things:

- **Last Known Good (LKG)** is a concrete thing to roll back to, not a guess.
- Supply-chain attestations (in-toto / SLSA provenance from CI) plug straight
  in: a release *arrives* with a claim of good, and the healer *confirms* it in
  production.
- An auditor can ask "prove this system was compliant on date X" and get a signed answer.

### Bootstrapping a baseline

A new patient starts in `observe` mode. The healer proposes a contract from
what it sees (running versions, config, current policy violations) and a
human reviews and signs it: **baseline v1**. After that, the baseline changes
only through signed updates, normally from the deploy pipeline.

### Verdicts

Evaluation produces a verdict, not a boolean:

| Verdict | Meaning | Typical response |
|---------|---------|-------------------|
| `healthy` | Contract holds | Record/refresh snapshot |
| `degraded` | Vitals off, invariants hold | Heal (L1–L3) |
| `drifted` | Differs from declared state, vitals fine | Reconcile, or propose making the drift official |
| `violated` | Security/compliance invariant broken | Contain/mitigate first, then heal, page per severity |
| `unknown` | Not enough data (probe down, stale) | Never act on unknown. Alert. |

## 3. Policies

Two kinds, kept strictly separate:

- **State policies**: what *good* looks like (feed the verdict).
- **Action policies**: what the *healer* is allowed to do about it (feed the policy gate).

### State policies, by drift class

**Faults (reliability)**
- `p99 latency(checkout) < 300ms over 5m`, `error_rate < 1%`
- No supervisor gave up (`max_restarts` exceeded) in the last 10 minutes
- No process mailbox above N, no memory growth slope above X for Y minutes
- Running release == declared release digest

**Exposures (AppSec / supply chain)**
- Every running image/release is signed by our CI key and has provenance
- No running component matches a CVE with CVSS ≥ 9 and a known exploit, unless a dated exception exists
- No dependency outside the approved SBOM / allow-list, and no known-malicious package
- No secret patterns in logs, crash dumps or env dumps
- TLS certs valid for at least 14 days, no weak ciphers
- No unexpected outbound destinations from the app (egress allow-list)

**Divergence (InfraSec / config)**
- Live infra == IaC plan (no drift), with an allowed-drift list
- Audit logging enabled everywhere it's declared
- No IAM/RBAC grants broader than declared; no `*:*`
- Host baseline checks pass (CIS-style: SSH config, auditd, patch level)
- No privileged containers outside the allow-list

### Action policies (the gate)

- Autonomy mode per patient/environment (`observe` / `assist` / `autopilot`)
- Which remedies may run without approval, by level, reversibility, blast radius
- Approvals: who, how many (two people for irreversible remedies)
- Budgets: max remedies per window, max LLM spend, max concurrent incidents
- Time rules: maintenance windows, change freezes
- Containment-first: for `violated` security verdicts, capture forensics
  *before* any remedy that destroys evidence (restart, redeploy)
- Exceptions: dated, owned, justified, and they expire

### Policy hygiene

- Policies are code: in git, reviewed, versioned, **signed** as bundles.
- The healer and its agents can **never** change policies. They can only
  propose policy changes like any other harden proposal.
- Every policy carries control mappings (e.g. CIS, NIST 800-53, ISO 27001),
  so verdicts double as compliance evidence.
- Policy changes are themselves audited and diffed in the evidence trail.

## 4. The engine

The evaluator is **deterministic, not an LLM**. Agents can *explain* a verdict
or suggest a contract, but they never compute it.

Proposed shape (see [ADR-0006](adr/0006-policy-engine.md)):

```
Healer.Contract           per-patient Health Contract (Elixir DSL, Spark-based)
Healer.Contract.Evaluator runs every rule against observed state → verdict + evidence
  ├─ native rules         vitals, BEAM invariants, simple predicates (Elixir)
  └─ OPA/Rego evaluator   security/infra policies (reuse existing Rego libraries)
Healer.Baseline           Known-Good Snapshots, LKG lookup, signing
Healer.Policy             action policies → the gate from 05-safety
```

Why both native rules and Rego:

- Vitals and BEAM checks are easiest and fastest in Elixir.
- Security and infra teams already write **Rego** (OPA, Gatekeeper, Conftest)
  and there are existing policy libraries. Supporting it means we import their
  policies instead of asking them to rewrite. OPA runs fine air-gapped, as a
  sidecar binary or compiled to WebAssembly and run in-process (e.g. via
  `wasmex`). That's to be validated in a spike.
- CEL and Cedar were considered. CEL is nice for small expressions (maybe for
  inline contract rules later). Cedar is aimed at authorization, a weaker fit for
  state invariants.
