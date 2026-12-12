#!/usr/bin/env bash
# Runs the healer and asks a connected probe read-only questions (Healer.Introspect).
#   tools/dev/ask.sh                 patient_zero, which must connect within 30 s
#   PATIENT=checkout tools/dev/ask.sh
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$(dirname "$0")/../.."
dev_db_up >/dev/null
cd apps/healer
dev_db_ready
# patient_zero's probe link is plaintext on loopback, and this healer's
# ingest takes no token (DEV ONLY): explicit opt-ins, as in healer.sh.
[ -n "${HEALS_TLS_CERT:-}" ] || export HEALS_INSECURE_LOOPBACK=1
[ -n "${HEALS_INGEST_TOKEN:-}${HEALS_INGEST_TOKENS:-}" ] || export HEALS_INGEST_INSECURE_LOOPBACK=1
mix run ../../tools/dev/ask.exs
