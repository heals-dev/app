#!/usr/bin/env bash
# OIDC sign-in for approvers, end to end (docs/18-approvals-and-heal-modes.md).
# Starts:
#
#   * a tiny local OpenID provider (tools/dev/oidc_idp.exs) on
#     https://localhost:7492, with the dev certificate (tools/dev/certs.sh);
#   * a healer (node heals_healer@127.0.0.1, Postgres from
#     tools/dev/compose.yml, its own database heals_oidc_demo, dropped and
#     created each run) with the approvals API on https://localhost:7490 and
#     OIDC on for that provider, its CA pinned.
#
# Then:
#
#   1. alice is an approver, linked to her identity at the provider
#      (mix healer.approvers oidc); mallory is not;
#   2. both run `heals login` (device flow): the script plays the person who
#      opens the provider's page and enters the code;
#   3. tools/dev/oidc_demo.exs runs a demo patient whose level 3 treatment
#      waits; mallory is refused, alice runs `heals approvals` and
#      `heals approve` with her OIDC session; the intent log records the
#      issuer and subject.
#
# Every process it starts is stopped at the end. Nothing else may listen on
# 7443, 7480, 7490 or 7492.
#
# DEV ONLY: distributed Erlang with the dev cookie, plaintext loopback probe
# link, an identity provider that signs in anyone.
set -euo pipefail
source "$(dirname "$0")/env.sh"
root="$(cd "$(dirname "$0")/../.." && pwd)"
cookie="${HEALS_DEV_COOKIE:-heals-dev-only}"
work="$(mktemp -d)"
chmod 700 "$work"
healer_pid=""
idp_pid=""
login_pids=()

cleanup() {
  for pid in "${login_pids[@]:-}" "$healer_pid" "$idp_pid"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$work"
}
trap cleanup EXIT

for port in 7443 7480 7490 7492; do
  if nc -z 127.0.0.1 "$port" 2>/dev/null; then echo "port $port is in use"; exit 1; fi
done

docker compose -f "$root/tools/dev/compose.yml" up -d --wait >/dev/null
[ -f "$root/tools/dev/certs/healer.crt" ] || "$root/tools/dev/certs.sh" >/dev/null
certs="$root/tools/dev/certs"
issuer="https://localhost:7492"

echo "building the heals CLI"
(cd "$root/apps/heals_cli" && mix deps.get --only prod >/dev/null && MIX_ENV=prod mix escript.build >/dev/null)
export HEALS_CLI="$root/apps/heals_cli/heals"

export DATABASE_URL="ecto://heals:heals-dev-only@localhost:5433/${HEALS_OIDC_DEMO_DB:-heals_oidc_demo}"
cd "$root/apps/healer"
mix compile >/dev/null
mix ecto.drop --quiet --force-drop
mix ecto.create --quiet
mix ecto.migrate --quiet

echo "starting the OpenID provider (log: $work/idp.log)"
mise exec -- mix run --no-start --no-compile ../../tools/dev/oidc_idp.exs \
  --port 7492 --cert "$certs/healer.crt" --key "$certs/healer.key" >"$work/idp.log" 2>&1 &
idp_pid=$!
for _ in $(seq 1 100); do
  nc -z 127.0.0.1 7492 2>/dev/null && break
  kill -0 "$idp_pid" 2>/dev/null || { cat "$work/idp.log"; echo "the provider did not start"; exit 1; }
  sleep 0.2
done

echo
echo "== approvers (mix healer.approvers): alice, linked to her OIDC identity"
mix healer.approvers add alice --by demo --name "Alice" --role 'oidc_demo=approve'
mix healer.approvers oidc alice --by demo --issuer "$issuer" --subject alice
mix healer.approvers list

echo
echo "starting the healer with OIDC for $issuer (log: $work/healer.log)"
HEALS_INSECURE_LOOPBACK=1 HEALS_INSECURE_LOOPBACK_ACT=1 HEALS_INGEST_INSECURE_LOOPBACK=1 \
  HEALS_APPROVALS_TLS_CERT="$certs/healer.crt" HEALS_APPROVALS_TLS_KEY="$certs/healer.key" \
  HEALS_OIDC_ISSUER="$issuer" HEALS_OIDC_CLIENT_ID=heals-cli HEALS_OIDC_CA="$certs/ca.crt" \
  mise exec -- elixir --name heals_healer@127.0.0.1 --cookie "$cookie" -S mix run --no-halt --no-compile \
  >"$work/healer.log" 2>&1 &
healer_pid=$!
for _ in $(seq 1 150); do
  nc -z 127.0.0.1 7443 2>/dev/null && nc -z 127.0.0.1 7490 2>/dev/null && break
  kill -0 "$healer_pid" 2>/dev/null || { cat "$work/healer.log"; echo "the healer did not start"; exit 1; }
  sleep 0.2
done

# heals login for one person: the CLI shows a code; "the person" enters it
# at the provider (here: a POST to its /activate page as that user).
mkdir -m 700 "$work/sessions"
login() { # who
  local who="$1" out="$work/login-$1.out"
  echo
  echo "$who\$ heals login --issuer $issuer --client-id heals-cli --idp-ca \$certs/ca.crt"
  HEALS_LOGIN_FILE="$work/sessions/$who.json" mise exec -- "$HEALS_CLI" login --issuer "$issuer" \
    --client-id heals-cli --idp-ca "$certs/ca.crt" >"$out" 2>&1 &
  local pid=$!
  login_pids+=("$pid")
  local code=""
  for _ in $(seq 1 100); do
    code="$(sed -n 's/.*enter the code: \([A-Z-]*\).*/\1/p' "$out")"
    [ -n "$code" ] && break
    sleep 0.1
  done
  [ -n "$code" ] || { cat "$out"; echo "no user code"; exit 1; }
  sed 's/^/  /' "$out"
  echo "  (in the browser, $who signs in at the provider and enters $code)"
  curl -sS --cacert "$certs/ca.crt" -d "user_code=$code" -d "user=$who" "$issuer/activate" | sed 's/^/  provider: /'
  wait "$pid"
  sed '1,/Waiting/d; s/^/  /' "$out"
}
login alice
login mallory
echo
echo "session files:"
ls -l "$work/sessions" | tail -n +2 | awk '{print "  " $1 "  " $NF}'

cd "$root/patients/patient_zero"
HEALS_URL=https://localhost:7490 HEALS_CA="$certs/ca.crt" DEMO_SESSIONS="$work/sessions" \
  mise exec -- elixir --name oidc_demo@127.0.0.1 --cookie "$cookie" \
  -S mix run --no-start ../../tools/dev/oidc_demo.exs

echo
echo "provider log:"
sed 's/^/  /' "$work/idp.log"
