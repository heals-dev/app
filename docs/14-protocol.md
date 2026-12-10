# 14 — The probe protocol (v1 draft)

One protocol between the healer and every probe or SDK, whatever its
language. Defined in protobuf under `protocol/heals/v1/`, carried over gRPC with
mTLS. Decision: [ADR-0008](adr/0008-any-stack-kubernetes-first.md).

## Shape

The probe **dials out** and opens one bidirectional stream. Apps never open an
inbound port.

```
service ProbeLink {
  rpc Connect(stream ProbeMessage) returns (stream HealerMessage);
}
```

```
probe ──Hello──────────────► healer        identity, protocol version, remedies, vitals
probe ◄─Welcome───────────── healer        session, limits (batch size, heartbeat)
probe ──SignalBatch────────► healer        symptoms, continuously
probe ◄─Query─────────────── healer        read-only question, if the probe offers it
probe ──QueryResult────────► healer
probe ◄─TreatmentRequest──── healer        signed: apply or roll back one remedy
probe ──TreatmentResult────► healer        applied, rejected, failed or rolled back
probe ◄►Heartbeat──────────► healer        every 15 s; silence makes verdicts unknown
```

## Messages

**Hello** (probe → healer, first message)
- `patient`, `probe_kind` (`beam`, `k8s`, `sdk-go`, `sdk-python`, …), `probe_version`
- `protocol_version` (`1.x`; minor versions only add fields)
- `remedies`: one `RemedyDescriptor` per registered remedy
- `vitals`: names of the health checks the probe runs
- `queries`: the read-only queries it answers (may be empty)

**RemedyDescriptor**: the `HealCore.Remedy` contract in protobuf
- `name`, `domain` (APP, INFRA, OPS), `level` (0–4), `reversibility`
  (REVERSIBLE, COMPENSATABLE, FORWARD_ONLY), `blast_radius` (PROCESS, SUBTREE,
  APPLICATION, NODE, EXTERNAL), `description`
- `params_schema`: JSON Schema for the params, so the healer can validate a
  plan before sending it

**Signal**: CloudEvents 1.0 attributes plus heals extensions
- `id`, `source`, `type` (`heals.signal.crash`, `heals.signal.supervisor_gave_up`,
  `heals.signal.telemetry`, `heals.signal.log`, `heals.signal.vital`,
  `heals.signal.drift`, `heals.signal.security`), `subject`, `time`
- extensions: `patient`, `severity`, `fingerprint`
- `data`: a JSON object (`google.protobuf.Struct`)
- The probe sends a fingerprint; the healer recomputes it and uses its own.
- **Fingerprint rule:** the first 16 hex characters of SHA-256 over
  `patient`, `kind`, `source` and `subject` as strings, joined by the unit
  separator `0x1F`; a missing subject is the empty string. Elixir atoms use
  their string form (`"Elixir.PatientZero.Worker"`).

**TreatmentRequest**: a `SignedEnvelope` around a `TreatmentStep`
- envelope: `payload` (the serialized step), `key_id`, `signature` (Ed25519)
- step: `treatment_id`, `step_index`, `patient`, `action` (APPLY or ROLLBACK),
  `remedy`, `params`, `undo_ref` (for rollback), `issued_at`, `expires_at`, `nonce`

**TreatmentResult**
- `treatment_id`, `step_index`, `outcome` (APPLIED, ROLLED_BACK, REJECTED, FAILED)
- `undo_ref`: an opaque handle; the probe keeps the real undo data locally
- `reason` when rejected or failed (below), `detail`, `duration_ms`

## What a probe checks before running anything

In this order. Any failure returns REJECTED with the reason and runs nothing.

| Check | Reason on failure |
|---|---|
| Signature valid, from a pinned healer key | `BAD_SIGNATURE` |
| `patient` is this probe's patient | `PATIENT_MISMATCH` |
| Not past `expires_at` (clock skew allowed: 30 s) | `EXPIRED` |
| `nonce` not seen before its expiry | `REPLAY` |
| Remedy registered locally | `UNKNOWN_REMEDY` |
| Local kill switch off | `KILL_SWITCH` |
| Local rate and blast-radius limits | `RATE_LIMITED` |
| Remedy's own `validate` | `INVALID_PARAMS` |

The probe trusts its own registry and limits, never the healer's claims:
a compromised healer can only ask for remedies the app registered, at the rate
the app allows.

## Identity and transport

- mTLS both ways. The probe's client certificate names its patient
  (SPIFFE-style, for example `spiffe://heals/patient/checkout`).
- Treatment signing keys are separate from TLS keys, so an in-cluster
  **relay** can forward streams without being able to forge treatments.
- Local BEAM development may use distributed Erlang, carrying the same message structs.

## Flow control and failure

- Signals are batched (the healer sets the maximum in Welcome).
- If the healer is unreachable, the probe keeps a bounded buffer, drops the
  oldest signals, and reports how many it dropped once reconnected.
- No heartbeat for 3 intervals: the healer marks the patient's data stale, so
  its verdict becomes `unknown` and nothing is applied.
- Reconnects use exponential backoff with jitter.

## Known limits (v1 draft)

- **Signals are delivered at most once.** A batch sent just as a stream dies
  is not resent. Planned fix: the healer acknowledges batches and the probe
  keeps them until acknowledged.
- **No transport authentication yet.** Phase 1 links are plaintext to a
  local healer, and the patient comes from `Hello`. With mTLS it comes from
  the probe's certificate.

## Versioning

- Package `heals.v1`. Within v1, changes only add fields; receivers ignore
  unknown fields.
- `Hello` carries the version; the healer refuses a major version it doesn't
  speak, with a clear error.
- One conformance suite in `protocol/` checks every probe and SDK.

## In the repository

| Path | What |
|---|---|
| `protocol/heals/v1/probe.proto` | The schema |
| `protocol/gen.sh` | Regenerates Go (`protocol/gen/go`) and Elixir (`libs/heal_protocol/lib/heals`) code |
| `libs/heal_protocol` | Elixir: conversions, Ed25519 signing, admission checks |
| `protocol/conformance/vectors.json` | Shared vectors: fingerprints and 13 admission cases, from a public test key |
| `protocol/conformance/*_test.go` | Go reads the same vectors |
