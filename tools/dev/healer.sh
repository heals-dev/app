#!/usr/bin/env bash
# Runs the healer locally: ProbeLink on 127.0.0.1:7443, Postgres from tools/dev/compose.yml.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$(dirname "$0")/../.."
docker compose -f tools/dev/compose.yml up -d --wait
cd apps/healer
mix ecto.create --quiet
mix ecto.migrate --quiet
mix run --no-halt
