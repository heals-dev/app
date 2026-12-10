#!/usr/bin/env bash
# Runs the healer and asks a connected probe read-only questions (Healer.Introspect).
#   tools/dev/ask.sh                 patient_zero, which must connect within 30 s
#   PATIENT=checkout tools/dev/ask.sh
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$(dirname "$0")/../.."
docker compose -f tools/dev/compose.yml up -d --wait >/dev/null
cd apps/healer
mix run ../../tools/dev/ask.exs
