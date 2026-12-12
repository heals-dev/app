#!/usr/bin/env bash
# Approvals that reach people, end to end (docs/18-approvals-and-heal-modes.md).
# Starts its own healer (node heals_healer@127.0.0.1, Postgres from
# tools/dev/compose.yml, its own database heals_approvals_demo, dropped and
# created each run) with the approvals API on https://localhost:7490 (the dev
# certificates from tools/dev/certs.sh) and a webhook to a tiny local
# receiver (tools/dev/approvals_receiver.py on 127.0.0.1:7491). Then runs
# tools/dev/approvals_demo.exs as a demo patient:
#
#   1. a level 3 reversible treatment waits; `heals approvals` lists it;
#      alice approves it with `heals approve`; kept
#   2. a forward-only one needs two people: the receiver gets the signed
#      request and relays carol's approval through the signed callback; bob
#      (deny only) is refused; alice approves; kept
#
# Every process it starts is stopped at the end. Nothing else may listen on
# 7443, 7480, 7490 or 7491.
#
# DEV ONLY: distributed Erlang (loopback only, the owner-only
# ~/.erlang.cookie; see env.sh), plaintext loopback probe
# link, secrets in a temporary folder.
set -euo pipefail
source "$(dirname "$0")/env.sh"
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
chmod 700 "$work"
healer_pid=""
receiver_pid=""

cleanup() {
  for pid in "$receiver_pid" "$healer_pid"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$work"
}
trap cleanup EXIT

for port in 7443 7480 7490 7491; do
  if nc -z 127.0.0.1 "$port" 2>/dev/null; then echo "port $port is in use"; exit 1; fi
done

docker compose -f "$root/tools/dev/compose.yml" up -d --wait >/dev/null
[ -f "$root/tools/dev/certs/healer.crt" ] || "$root/tools/dev/certs.sh" >/dev/null
certs="$root/tools/dev/certs"

echo "building the heals CLI"
(cd "$root/apps/heals_cli" && mix deps.get --only prod >/dev/null && MIX_ENV=prod mix escript.build >/dev/null)
export HEALS_CLI="$root/apps/heals_cli/heals"

# The webhook's secrets, and its config: a JSON file only the healer reads.
umask 077
openssl rand -hex 32 >"$work/webhook.secret"
openssl rand -hex 32 >"$work/callback.secret"
cat >"$work/webhooks.json" <<JSON
[{"id": "oncall", "url": "http://127.0.0.1:7491/hook",
  "secret": "$(cat "$work/webhook.secret")",
  "callback_secret": "$(cat "$work/callback.secret")",
  "patients": ["approvals_demo"]}]
JSON

export DATABASE_URL="ecto://heals:heals-dev-only@localhost:5433/${HEALS_APPROVALS_DEMO_DB:-heals_approvals_demo}"
cd "$root/apps/healer"
mix ecto.drop --quiet --force-drop
mix ecto.create --quiet
mix ecto.migrate --quiet

echo "== approvers (mix healer.approvers)"
mix healer.approvers add alice --by demo --name "Alice" --role 'approvals_demo=approve'
mix healer.approvers add bob --by demo --name "Bob" --role '*=deny'
mix healer.approvers add carol --by demo --name "Carol" --role 'approvals_demo=approve' --relay oncall
mkdir -p "$work/tokens"
for who in alice bob carol; do
  mix healer.approvers token "$who" --by demo | tail -1 >"$work/tokens/$who.token"
done
mix healer.approvers list
echo "(tokens printed once, kept in files with mode 0600)"

echo
echo "starting the healer (log: $work/healer.log)"
HEALS_INSECURE_LOOPBACK=1 HEALS_INSECURE_LOOPBACK_ACT=1 HEALS_INGEST_INSECURE_LOOPBACK=1 \
  HEALS_APPROVALS_TLS_CERT="$certs/healer.crt" HEALS_APPROVALS_TLS_KEY="$certs/healer.key" \
  HEALS_APPROVAL_WEBHOOKS_FILE="$work/webhooks.json" \
  ERL_AFLAGS="$HEALS_DEV_DIST" mise exec -- elixir --name heals_healer@127.0.0.1 -S mix run --no-halt \
  >"$work/healer.log" 2>&1 &
healer_pid=$!
for _ in $(seq 1 150); do
  nc -z 127.0.0.1 7443 2>/dev/null && nc -z 127.0.0.1 7490 2>/dev/null && break
  kill -0 "$healer_pid" 2>/dev/null || { cat "$work/healer.log"; echo "the healer did not start"; exit 1; }
  sleep 0.2
done

python3 -I "$root/tools/dev/approvals_receiver.py" --port 7491 --webhook oncall \
  --secret-file "$work/webhook.secret" --callback-secret-file "$work/callback.secret" \
  --healer https://localhost:7490 --ca "$certs/ca.crt" --relay-as carol &
receiver_pid=$!
for _ in $(seq 1 50); do nc -z 127.0.0.1 7491 2>/dev/null && break; sleep 0.1; done

cd "$root/patients/patient_zero"
HEALS_URL=https://localhost:7490 HEALS_CA="$certs/ca.crt" DEMO_TOKENS="$work/tokens" \
  ERL_AFLAGS="$HEALS_DEV_DIST" mise exec -- elixir --name approvals_demo@127.0.0.1 \
  -S mix run --no-start ../../tools/dev/approvals_demo.exs
