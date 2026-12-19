# Roadmap

heals-reporter sends what a heals install sees and decides to sinks. Each sink
is off by default and has its own detail level. Reporting never changes what
heals decides.

## Phase 1: the foundation (built)

- Record type, the strip step (addresses, host names, secret-like values), and
  the detail levels `none`, `stack` and `full`.
- Internal sinks: JSON Lines file, and Prometheus metrics (textfile).
- External sinks: RSS feed, OSV-shaped entry files, and a signed JSON webhook
  (HTTPS by default, HMAC-SHA256 signature).
- Tests for the strip step, the detail levels, every sink, and the pipeline.

## Phase 2: wire it to the healer

- The healer hands its records (incidents, decisions, approvals, remedies,
  recovery reports) to the reporter.
- Settings from a file and environment variables. Everything off by default.
- Done when real incidents on a test install produce a JSON Lines file, the
  metrics, and an RSS feed, and no identifier appears in any external output.

## Phase 3: package it

- A release of the reporter, and the `milsiz/heals-reporter` image on Docker Hub.
- A Helm option and a Compose option that run the reporter beside the healer.
- A health endpoint, and a check that the settings are valid before start.

## Phase 4: make delivery reliable

- Each sink keeps its position, so a restart does not send an item twice.
- Retry with backoff for the webhook, and a failure count in the metrics.
- A rate limit per sink, so one busy incident cannot flood a receiver.

## Phase 5: community and learning

- Recovery reports end with a post-mortem, generated from the record.
- Entry files follow the agreed entry format (see the plan in the docs repo).
- The replay skill reads the same records.

## Later

- The registry: publishing and pulling entries, verified installs, and an
  allowlist for teams. It needs the verification design first, and it isn't
  started.
