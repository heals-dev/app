#!/usr/bin/env bash
# Learning down the ladder, end to end (docs/19-learning.md). Starts its own
# healer (as the node heals_healer@127.0.0.1, Postgres from tools/dev/compose.yml,
# in its own database, heals_learning_demo, dropped and created each run),
# runs tools/dev/learning_demo.exs as a demo patient next to it, prints the
# Scribe's report and similar incidents with `mix healer.learning`, and stops
# the healer. Nothing else may listen on 7443, 7480 or 7490.
#
#   1. an incident no runbook treats; alice proposes reset_cache, bob approves it; kept
#   2. heals records a runbook candidate; bob promotes it (assist)
#   3. the same failure again: the learned runbook proposes, alice approves; kept
#   4. the report and similar incidents
#
# DEV ONLY: distributed Erlang (loopback only, the owner-only
# ~/.erlang.cookie; see env.sh), plaintext loopback probe link.
set -euo pipefail
source "$(dirname "$0")/env.sh"
root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp)"
log="$(mktemp)"
healer_pid=""

cleanup() {
  if [ -n "$healer_pid" ] && kill -0 "$healer_pid" 2>/dev/null; then
    kill "$healer_pid" 2>/dev/null || true
    wait "$healer_pid" 2>/dev/null || true
  fi
  rm -f "$out" "$log"
}
trap cleanup EXIT

docker compose -f "$root/tools/dev/compose.yml" up -d --wait >/dev/null
export DATABASE_URL="ecto://heals:heals-dev-only@localhost:5433/${HEALS_LEARNING_DEMO_DB:-heals_learning_demo}"
cd "$root/apps/healer"
mix ecto.drop --quiet --force-drop
mix ecto.create --quiet
mix ecto.migrate --quiet

echo "starting the healer (log: $log)"
HEALS_INSECURE_LOOPBACK=1 HEALS_INSECURE_LOOPBACK_ACT=1 HEALS_INGEST_INSECURE_LOOPBACK=1 \
  ERL_AFLAGS="$HEALS_DEV_DIST" mise exec -- elixir --name heals_healer@127.0.0.1 -S mix run --no-halt >"$log" 2>&1 &
healer_pid=$!
for _ in $(seq 1 150); do
  nc -z 127.0.0.1 7443 2>/dev/null && break
  kill -0 "$healer_pid" 2>/dev/null || { cat "$log"; echo "the healer did not start"; exit 1; }
  sleep 0.2
done

cd "$root/patients/patient_zero"
LEARNING_DEMO_OUT="$out" ERL_AFLAGS="$HEALS_DEV_DIST" mise exec -- elixir --name learning_demo@127.0.0.1 \
  -S mix run --no-start ../../tools/dev/learning_demo.exs
incident="$(cat "$out")"

cd "$root/apps/healer"
echo
echo "== mix healer.learning report $incident"
mix healer.learning report "$incident"
echo "== mix healer.learning similar $incident"
mix healer.learning similar "$incident"
echo "== mix healer.learning runbooks"
mix healer.learning runbooks | grep -E '^learned/' || true
