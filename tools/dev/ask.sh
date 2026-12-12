#!/usr/bin/env bash
# Runs the healer and asks a connected probe read-only questions (Healer.Introspect).
#   tools/dev/ask.sh                 patient_zero, which must connect within 30 s
#   PATIENT=checkout tools/dev/ask.sh
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$(dirname "$0")/../.."
dev_db_up >/dev/null
cd apps/healer
mix run ../../tools/dev/ask.exs
