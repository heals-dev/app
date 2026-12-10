# ADR-0004: Apache-2.0 probes, AGPL-3.0 + commercial healer

- Status: Proposed
- Date: 2026-12-10

## Context

Open source from the start, a self-hosted commercial offering, and air-gapped
customers. Probes are embedded in customers' code. The healer is the product.
Details in [08-licensing-and-distribution.md](../08-licensing-and-distribution.md).

## Decision

- `heal_core`, `heal_probe` and adapters: Apache-2.0.
- `healer` and console: AGPL-3.0, also offered under a commercial licence.
- Enterprise add-ons: commercial.
- CLA for contributions to dual-licensed parts.
- Licences are offline, signed files. No phone-home.

## Consequences

- Probes are easy to adopt. The core can't be quietly resold as a closed SaaS.
- Some companies avoid AGPL, and that's the commercial licence's market.
- A CLA adds friction for contributors.
- Alternative (all Apache-2.0, open core) stays open until the first public release.
