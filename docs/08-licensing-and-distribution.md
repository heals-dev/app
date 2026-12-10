# 08 — Licensing and distribution

Draft, and not legal advice. Get a lawyer to look at it before the first public release.

## Goals

- Open source from day one: real, OSI-approved licences, not "source available".
- A sustainable business from self-hosted licences and support.
- Fully usable in air-gapped environments, including licensing and updates.

## Recommended split

| Component | Licence | Why |
|-----------|---------|-----|
| `heal_core`, `heal_probe`, adapters/probes | **Apache-2.0** | Embedded in customers' own apps and infra. Must be permissive or legal teams block it. Includes a patent grant. |
| `healer` (the brain) and the console | **AGPL-3.0**, plus a **commercial licence** | Fully open and self-hostable, but a cloud provider can't resell it as a closed service. Companies that won't accept AGPL buy the commercial licence. |
| Enterprise add-ons | **Commercial** | Things that big, regulated buyers need and individuals don't (below). |

Alternative if adoption matters more than protection: everything Apache-2.0,
with an open-core enterprise edition. Simpler, friendlier, and easier to copy.
Decide before the first outside contribution. Relicensing later is painful.

Avoid BSL/FSL/SSPL if "open source" is part of the pitch. They aren't
OSI-approved, and security and public-sector buyers notice.

## Enterprise / commercial edition (candidates)

- SSO (SAML/OIDC), fine-grained RBAC, multi-tenant/multi-patient fleets
- Compliance packs: control mappings and evidence exports for frameworks such
  as ISO 27001, SOC 2, NIS2, DORA
- FIPS-validated crypto builds, hardened/STIG-style images
- Air-gap bundles: offline installer, offline update bundles, mirrored vuln feeds
- Signed premium remedy/runbook packs (e.g. cloud, Kubernetes, database)
- HA/cluster mode for the healer, long-term evidence retention
- Support, SLAs, indemnity

## Contributions

- Dual licensing (AGPL + commercial) needs the right to relicense contributions,
  so use a **CLA**. Apache-only needs nothing more than **DCO** sign-offs.
- `SECURITY.md` with a disclosure process from day one. It's a security
  product, so this has to be there.

## Air-gapped distribution

- **Licence**: an offline, signed licence file (e.g. Ed25519 signature over
  customer, edition, expiry and limits). Verified locally. No activation
  server, no phone-home, no telemetry by default.
- **Artifacts**: OCI images + Mix releases + a single offline bundle (tarball
  with images, checksums, SBOM, signatures).
- **Supply chain**: reproducible builds where possible, Sigstore/cosign
  signatures (with an offline verify path), SBOM (CycloneDX/SPDX), SLSA
  provenance, dependency pinning, `mix hex.audit` / `mix deps.audit` in CI.
- **Models**: local LLMs. Ship model manifests with checksums and let
  customers bring weights through their own transfer process. Cloud LLMs are an
  optional provider, never required.
- **Updates**: signed update bundles, including remedy packs and vuln data,
  imported by hand across the air gap.
