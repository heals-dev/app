#!/usr/bin/env bash
# Runs the healer locally: ProbeLink on 127.0.0.1:7443, Postgres from tools/dev/compose.yml.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$(dirname "$0")/../.."
docker compose -f tools/dev/compose.yml up -d --wait
# Plaintext probe link on loopback for the demos: an explicit opt-in, and
# allowed to act. With HEALS_TLS_CERT set the healer uses mutual TLS instead.
if [ -z "${HEALS_TLS_CERT:-}" ]; then
  export HEALS_INSECURE_LOOPBACK="${HEALS_INSECURE_LOOPBACK:-1}"
  export HEALS_INSECURE_LOOPBACK_ACT="${HEALS_INSECURE_LOOPBACK_ACT:-1}"
fi
cd apps/healer
mix ecto.create --quiet
mix ecto.migrate --quiet
mix run --no-halt
