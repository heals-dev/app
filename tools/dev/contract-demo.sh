#!/usr/bin/env bash
# A heal triggered by a health contract, not a crash (docs/21-health-contracts.md).
# Starts its own healer (Postgres from tools/dev/compose.yml, in its own
# database, heals_contract_demo, dropped and created each run), runs patient
# zero next to it with tools/dev/contract_demo.exs, prints what the healer
# recorded, and stops the healer. Nothing else may listen on 7443, 7480 or 7490.
#
# Patient zero's payment gateway gets slow (PatientZero.Faults :slow_dependency):
# charges time out at 300 ms. Nothing crashes. The probe reports the charge
# latency as a vital every 5 s; patient zero's contract (config :healer,
# :contracts) says p95 of payments.charge above 250 ms over 30 s is degraded.
# The healer's contract watch sees the breach and raises it as an incident;
# the patient_zero/slow_payments runbook (contract: "charge_latency") sends one
# signed step, open_circuit; the settle-window verification evaluates the
# contract again, counting only the probe's own readings, and needs fresh
# readings of charge_latency below the threshold to keep the treatment.
#
# DEV ONLY: plaintext loopback probe link, allowed to act.
set -euo pipefail
source "$(dirname "$0")/env.sh"
root="$(cd "$(dirname "$0")/../.." && pwd)"
db="${HEALS_CONTRACT_DEMO_DB:-heals_contract_demo}"
log="$(mktemp)"
healer_pid=""

cleanup() {
  if [ -n "$healer_pid" ] && kill -0 "$healer_pid" 2>/dev/null; then
    kill "$healer_pid" 2>/dev/null || true
    wait "$healer_pid" 2>/dev/null || true
  fi
  rm -f "$log"
}
trap cleanup EXIT

for port in 7443 7480 7490; do
  if nc -z 127.0.0.1 "$port" 2>/dev/null; then
    echo "port $port is in use: stop whatever listens there first"
    exit 1
  fi
done

docker compose -f "$root/tools/dev/compose.yml" up -d --wait >/dev/null
export DATABASE_URL="ecto://heals:heals-dev-only@localhost:5433/$db"
cd "$root/apps/healer"
mix ecto.drop --quiet --force-drop
mix ecto.create --quiet
mix ecto.migrate --quiet

echo "starting the healer (log: $log)"
HEALS_INSECURE_LOOPBACK=1 HEALS_INSECURE_LOOPBACK_ACT=1 HEALS_INGEST_INSECURE_LOOPBACK=1 \
  mise exec -- mix run --no-halt >"$log" 2>&1 &
healer_pid=$!
for _ in $(seq 1 150); do
  nc -z 127.0.0.1 7443 2>/dev/null && break
  kill -0 "$healer_pid" 2>/dev/null || { cat "$log"; echo "the healer did not start"; exit 1; }
  sleep 0.2
done

cd "$root/patients/patient_zero"
unset DATABASE_URL
mix run ../../tools/dev/contract_demo.exs

psql() { docker exec heals-dev-postgres-1 psql -U heals -d "$db" "$@"; }
echo
echo "== the healer's log: contract and treatment lines"
grep -E '\[(info|warning)\] healer: .*(contract rule|slow_payments)' "$log" | sed -E 's/^[0-9:. ]*//' | head -10 || true
echo
echo "== incidents"
psql -c "select kind, source, severity, signal_count from incidents where patient = 'patient_zero' order by first_seen_at"
echo "== treatment"
psql -c "select runbook, decision, state, reason from treatments"
echo "== intent log (verification evidence)"
psql -At -c "select event || ' ' || data::text from intent_log where treatment_id is not null order by seq"
