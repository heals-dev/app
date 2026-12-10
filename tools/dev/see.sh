#!/usr/bin/env bash
# Phase 1 demo, step 2: break patient zero while tools/dev/healer.sh runs.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$(dirname "$0")/../../patients/patient_zero"
mix run ../../tools/dev/see.exs
docker exec afaik-dev-postgres-1 psql -U afaik -d afaik_dev -c \
  "select kind, source, severity, signal_count from incidents where status = 'open' order by first_seen_at"
