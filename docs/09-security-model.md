# 09 — Security model

Two sides of the same coin:

- **A. Security as something we heal**: product capabilities.
- **B. Security of the healer itself**: our posture. The healer can change
  production. Compromising it means compromising everything it heals, so it
  has to be the best-defended thing in the estate.

---

## A. What we heal

Each domain has the same shape: **detectors** (symptoms) → **diagnosis** →
**remedies** from the closed catalogue → **verification** → **evidence**.

### AppSec

| Symptom | Remedy |
|---------|--------|
| Known-vulnerable dependency (advisory DB, mirrored offline) | Upgrade PR with passing tests (L4), or a temporary mitigation (feature off, WAF rule) |
| Secret in a log, crash dump, repo or env | Rotate + revoke + scrub, then a regression check |
| Runtime anomaly (unexpected outbound connection, shell spawn, odd ports) | Isolate the process/pod, capture forensics, page a human |
| Auth/abuse patterns (credential stuffing, scraping) | Rate limit, block, step-up auth |
| Security regression in a deploy (headers, CSP, debug mode on) | Roll back the config/flag |

### InfraSec

| Symptom | Remedy |
|---------|--------|
| IaC drift (OpenTofu/Terraform, K8s manifests vs live) | Reconcile, or open a PR to make the drift official |
| Exposed port, public bucket, overly broad IAM/RBAC | Close/narrow, with rollback |
| Expiring/weak TLS certs, weak ciphers | Renew/rotate, fix config |
| Host baseline drift (CIS-style checks, disabled auditd, SSH config) | Reconcile to baseline |
| Kubernetes policy violations (privileged pods, no resource limits) | Contain/quarantine, PR fix |

### Supply chain (customer side)

| Symptom | Remedy |
|---------|--------|
| Unsigned / unverifiable image or release about to deploy | Block (admission policy), alert |
| Dependency typosquat / malicious package advisory | Pin to known-good, remove, open a PR |
| Lockfile or base-image drift from an approved SBOM | Reconcile, or require approval |
| Compromised CI signal (unexpected workflow change, new secret access) | Freeze pipeline, rotate CI secrets, page |
| New CVE matches a deployed SBOM component | Rank by reachability/exposure → patch or mitigate |

A useful asset: **SBOMs of what's actually running** (not just what was
built). The healer can produce and keep these for patients it observes.

### OpSec

- Secret hygiene: rotation schedules, leaked-credential response
- Access hygiene: stale accounts/keys, privilege creep
- Incident response: containment playbooks, forensics capture before remediation
  (evidence first, then fix)

---

## B. Securing the healer itself

### Threat model (first pass)

| Threat | Mitigation |
|--------|------------|
| Attacker takes over the healer → controls every patient | Healer has no ambient power: patients only accept signed treatments for remedies they registered; per-patient keys; budgets enforced **in the probe too** |
| Prompt injection via logs/errors/state | Tool output is data; closed catalogue; policy gate uses remedy metadata, not agent claims; a second, non-LLM check before execution |
| Malicious remedy/runbook pack | Packs are signed; probes verify signatures; allow-list per patient |
| Compromised LLM provider/model | Local-first models with checksummed weights; models can only propose |
| Healer ↔ probe channel abuse | **No plain distributed Erlang across trust boundaries** (see below); mTLS, narrow protocol |
| Insider misuse | RBAC, approvals with two people for irreversible remedies, tamper-evident audit log |
| Our own supply chain compromised | Section below |

### Distributed Erlang warning

Plain distributed Erlang with a shared cookie gives **full remote code
execution** in both directions. That's fine for the dev cluster, not for
production in a security product. Plan:

- Dev / local mode: dist Erlang, for convenience.
- Production: the probe talks to the healer over **mTLS with a narrow,
  versioned protocol** (signals out, signed treatment requests in). The probe
  validates every request against its own remedy registry and limits.
  The healer never gets a remote shell on the patient.
- If dist Erlang is used at all in production (e.g. healer HA cluster), it runs
  over TLS distribution (`-proto_dist inet_tls`) and only between healer nodes.

### Defence in depth in the probe

The probe is the last line of defence and must assume the healer may be compromised:

- Only executes remedies compiled into / registered by the patient
- Verifies treatment signatures and freshness (no replay)
- Enforces its own rate limits and blast-radius limits
- Local kill switch the patient's operators control
- Writes its own local audit record, independent of the healer

### Tamper-evident audit

Append-only log with hash chaining (each record includes the previous hash);
periodic signed checkpoints; exportable for offline verification.

### Our own supply chain

- Minimal dependencies, especially in `heal_probe`
- Pinned deps + `mix.lock` review, `mix hex.audit`, `mix deps.audit`, Sobelow (Phoenix SAST)
- Reproducible releases where possible; SBOM (CycloneDX) per release
- Signed artifacts (cosign/Sigstore, plus an offline verify path), SLSA provenance
- Hardened CI: pinned actions by SHA, least-privilege tokens, protected release branch, two-person release
- Signed commits/tags for releases
- `SECURITY.md`, coordinated disclosure, published advisories
- We eat our own cooking: the healer heals its own deployment
