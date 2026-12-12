#!/usr/bin/env bash
# OIDC sign-in for approvers, end to end (docs/18-approvals-and-heal-modes.md).
#
# The OpenID provider, by HEALS_DEMO_IDP:
#
#   keycloak (default)  Keycloak in Docker (image pinned by digest below),
#                       published on 127.0.0.1:7492 only, https with the dev
#                       certificate, a throwaway realm "heals" imported at
#                       start: a public client heals-cli with the device
#                       grant and a groups claim, users alice, bob (group
#                       oncall) and mallory with random passwords made for
#                       this run. The container is removed at the end; it
#                       has no volumes.
#   dev                 tools/dev/oidc_idp.exs, a tiny provider that signs in
#                       anyone (no Docker).
#
# Then a healer (node heals_healer@127.0.0.1, Postgres from
# tools/dev/compose.yml, its own database heals_oidc_demo, dropped and created
# each run) with the approvals API on https://localhost:7490 and OIDC on for
# that provider: its CA pinned, mapping by subject then verified email
# (@example.com), and the group oncall adding oidc_demo=approve.
#
#   1. approvers: alice, linked to her subject at the provider
#      (mix healer.approvers oidc); bob@example.com, stored role *=deny only;
#      mallory is no approver;
#   2. each runs `heals login` (device flow); the script plays the person who
#      opens the provider's page, signs in and enters the code;
#   3. tools/dev/oidc_demo.exs runs a demo patient whose level 3 treatment
#      waits; mallory is refused; alice and bob see how they signed in; bob
#      approves with the role his group gives him; the intent log records
#      the issuer and subject.
#
# Every process and container it starts is stopped at the end. Nothing else
# may listen on 7443, 7480, 7490 or 7492.
#
# DEV ONLY: distributed Erlang (loopback only, the owner-only
# ~/.erlang.cookie; see env.sh), plaintext loopback probe
# link, throwaway identities.
set -euo pipefail
source "$(dirname "$0")/env.sh"
root="$(cd "$(dirname "$0")/../.." && pwd)"
idp_kind="${HEALS_DEMO_IDP:-keycloak}"
keycloak_image="quay.io/keycloak/keycloak:26.8.2@sha256:b12c63c23040beff917078db3d32acfefae21383dc96362cd4b47dd7a9e3ec43"
container="heals-oidc-demo-keycloak"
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
  if [ "$idp_kind" = keycloak ]; then docker rm -f "$container" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

for port in 7443 7480 7490 7492; do
  if nc -z 127.0.0.1 "$port" 2>/dev/null; then echo "port $port is in use"; exit 1; fi
done

docker compose -f "$root/tools/dev/compose.yml" up -d --wait >/dev/null
[ -f "$root/tools/dev/certs/healer.crt" ] || "$root/tools/dev/certs.sh" >/dev/null
certs="$root/tools/dev/certs"

echo "building the heals CLI"
(cd "$root/apps/heals_cli" && mix deps.get --only prod >/dev/null && MIX_ENV=prod mix escript.build >/dev/null)
export HEALS_CLI="$root/apps/heals_cli/heals"

export DATABASE_URL="ecto://heals:heals-dev-only@localhost:5433/${HEALS_OIDC_DEMO_DB:-heals_oidc_demo}"
cd "$root/apps/healer"
mix compile >/dev/null
mix ecto.drop --quiet --force-drop
mix ecto.create --quiet
mix ecto.migrate --quiet

# --- The provider -------------------------------------------------------------

case "$idp_kind" in
  keycloak)
    issuer="https://localhost:7492/realms/heals"
    alice_sub="6f1c9a52-0d0e-4a1b-9c55-a11ce0000001"
    # The container reads this folder: the realm (throwaway passwords) and the
    # dev TLS key in PKCS#8. Only this user can reach it ($work is 0700).
    kc="$work/keycloak"
    mkdir -m 755 "$kc"
    openssl pkcs8 -topk8 -nocrypt -in "$certs/healer.key" -out "$kc/tls.key"
    cp "$certs/healer.crt" "$kc/tls.crt"
    for who in alice bob mallory; do openssl rand -hex 16 | tr -d '\n' >"$work/$who.password"; done
    user() { # name id groups
      printf '{"id":"%s","username":"%s","email":"%s@example.com","emailVerified":true,"firstName":"%s","lastName":"Demo","enabled":true,"groups":%s,"credentials":[{"type":"password","value":"%s","temporary":false}]}' \
        "$2" "$1" "$1" "$1" "$3" "$(cat "$work/$1.password")"
    }
    cat >"$kc/heals-realm.json" <<JSON
{"realm": "heals", "enabled": true, "sslRequired": "all",
 "clients": [{"clientId": "heals-cli", "publicClient": true, "standardFlowEnabled": false,
   "directAccessGrantsEnabled": false, "implicitFlowEnabled": false,
   "attributes": {"oauth2.device.authorization.grant.enabled": "true"},
   "protocolMappers": [{"name": "groups", "protocol": "openid-connect",
     "protocolMapper": "oidc-group-membership-mapper",
     "config": {"claim.name": "groups", "full.path": "false", "id.token.claim": "true",
                "access.token.claim": "true", "userinfo.token.claim": "true"}}]}],
 "groups": [{"name": "oncall"}],
 "users": [$(user alice "$alice_sub" '[]'),
           $(user bob 6f1c9a52-0d0e-4a1b-9c55-b0b000000002 '["/oncall"]'),
           $(user mallory 6f1c9a52-0d0e-4a1b-9c55-ba11e7000003 '[]')]}
JSON
    chmod 644 "$kc"/*
    echo "starting Keycloak ($keycloak_image) on 127.0.0.1:7492"
    docker run -d --rm --name "$container" -p 127.0.0.1:7492:8443 \
      -e KC_BOOTSTRAP_ADMIN_USERNAME="admin-$(openssl rand -hex 4)" \
      -e KC_BOOTSTRAP_ADMIN_PASSWORD="$(openssl rand -hex 16)" \
      -v "$kc:/opt/keycloak/data/import:ro" -v "$kc:/certs:ro" \
      "$keycloak_image" start-dev --import-realm --hostname=https://localhost:7492 \
      --https-port=8443 --http-enabled=false \
      --https-certificate-file=/certs/tls.crt --https-certificate-key-file=/certs/tls.key >/dev/null
    ;;
  dev)
    issuer="https://localhost:7492"
    alice_sub="alice"
    echo "starting the dev OpenID provider (log: $work/idp.log)"
    mise exec -- mix run --no-start --no-compile ../../tools/dev/oidc_idp.exs \
      --port 7492 --cert "$certs/healer.crt" --key "$certs/healer.key" >"$work/idp.log" 2>&1 &
    idp_pid=$!
    ;;
  *) echo "HEALS_DEMO_IDP must be keycloak or dev"; exit 1 ;;
esac

for _ in $(seq 1 180); do
  curl -sf --cacert "$certs/ca.crt" "$issuer/.well-known/openid-configuration" >/dev/null && break
  if [ -n "$idp_pid" ] && ! kill -0 "$idp_pid" 2>/dev/null; then cat "$work/idp.log"; exit 1; fi
  sleep 1
done
curl -sf --cacert "$certs/ca.crt" "$issuer/.well-known/openid-configuration" >/dev/null ||
  { [ "$idp_kind" = keycloak ] && docker logs "$container" | tail -30; echo "the provider did not start"; exit 1; }
echo "provider up: $issuer"

# --- Approvers and the healer ------------------------------------------------

echo
echo "== approvers (mix healer.approvers)"
mix healer.approvers add alice --by demo --name "Alice" --role 'oidc_demo=approve'
mix healer.approvers oidc alice --by demo --issuer "$issuer" --subject "$alice_sub"
mix healer.approvers add bob@example.com --by demo --name "Bob" --role '*=deny'
mix healer.approvers list

echo
echo "starting the healer with OIDC for $issuer (log: $work/healer.log)"
echo "  HEALS_OIDC_MAP_BY=subject,email HEALS_OIDC_EMAIL_DOMAINS=example.com HEALS_OIDC_GROUP_ROLES='oncall:oidc_demo=approve'"
HEALS_INSECURE_LOOPBACK=1 HEALS_INSECURE_LOOPBACK_ACT=1 HEALS_INGEST_INSECURE_LOOPBACK=1 \
  HEALS_APPROVALS_TLS_CERT="$certs/healer.crt" HEALS_APPROVALS_TLS_KEY="$certs/healer.key" \
  HEALS_OIDC_ISSUER="$issuer" HEALS_OIDC_CLIENT_ID=heals-cli HEALS_OIDC_CA="$certs/ca.crt" \
  HEALS_OIDC_MAP_BY=subject,email HEALS_OIDC_EMAIL_DOMAINS=example.com \
  HEALS_OIDC_GROUP_ROLES='oncall:oidc_demo=approve' \
  ERL_AFLAGS="$HEALS_DEV_DIST" mise exec -- elixir --name heals_healer@127.0.0.1 -S mix run --no-halt --no-compile \
  >"$work/healer.log" 2>&1 &
healer_pid=$!
for _ in $(seq 1 150); do
  nc -z 127.0.0.1 7443 2>/dev/null && nc -z 127.0.0.1 7490 2>/dev/null && break
  kill -0 "$healer_pid" 2>/dev/null || { cat "$work/healer.log"; echo "the healer did not start"; exit 1; }
  sleep 0.2
done

# --- heals login ---------------------------------------------------------------

# What the person does in a browser: open the verification page, sign in,
# grant access.
enter_code() { # who verification-url
  local who="$1" url="$2" jar="$work/jar-$1"
  if [ "$idp_kind" = dev ]; then
    curl -sS --cacert "$certs/ca.crt" -d "user_code=${url##*user_code=}" -d "user=$who" "$issuer/activate"
    return
  fi
  local page action consent code
  page="$(curl -sS -c "$jar" -b "$jar" -L --cacert "$certs/ca.crt" "$url")"
  action="$(sed -n 's/.*id="kc-form-login"[^>]*action="\([^"]*\)".*/\1/p' <<<"$page" | sed 's/&amp;/\&/g')"
  page="$(curl -sS -c "$jar" -b "$jar" -L --cacert "$certs/ca.crt" \
    --data-urlencode "username=$who" --data-urlencode "password@$work/$who.password" "$action")"
  consent="$(sed -n 's/.*action="\(\/realms\/heals\/login-actions\/consent[^"]*\)".*/\1/p' <<<"$page" | sed 's/&amp;/\&/g')"
  code="$(sed -n 's/.*name="code" value="\([^"]*\)".*/\1/p' <<<"$page")"
  if [ -n "$consent" ]; then
    page="$(curl -sS -c "$jar" -b "$jar" -L --cacert "$certs/ca.crt" \
      --data-urlencode "code=$code" -d accept=Yes "https://localhost:7492$consent")"
  fi
  sed -n 's/.*kc-page-title">[[:space:]]*\([^<]*\).*/\1/p' <<<"$page" | head -1
}

mkdir -m 700 "$work/sessions"
login() { # who
  local who="$1" out="$work/login-$1.out"
  echo
  echo "$who\$ heals login --issuer $issuer --client-id heals-cli --idp-ca \$certs/ca.crt"
  HEALS_LOGIN_FILE="$work/sessions/$who.json" mise exec -- "$HEALS_CLI" login --issuer "$issuer" \
    --client-id heals-cli --idp-ca "$certs/ca.crt" >"$out" 2>&1 &
  local pid=$!
  login_pids+=("$pid")
  local url=""
  for _ in $(seq 1 100); do
    url="$(sed -n 's/^To sign in, open \(.*\)$/\1/p' "$out")"
    [ -n "$url" ] && break
    sleep 0.1
  done
  [ -n "$url" ] || { cat "$out"; echo "no verification URL"; exit 1; }
  sed 's/^/  /' "$out"
  echo "  (in a browser, $who opens the page, signs in at the provider and grants access)"
  local said
  said="$(enter_code "$who" "$url")"
  echo "  provider: $said"
  case "$said" in
    *"Signed in"* | *"Successful"*) ;;
    *) echo "the provider did not take the code"; exit 1 ;;
  esac
  wait "$pid"
  sed '1,/Waiting/d; s/^/  /' "$out"
}
login alice
login bob
login mallory
echo
echo "session files:"
ls -l "$work/sessions" | tail -n +2 | awk '{print "  " $1 "  " $NF}'

cd "$root/patients/patient_zero"
HEALS_URL=https://localhost:7490 HEALS_CA="$certs/ca.crt" DEMO_SESSIONS="$work/sessions" \
  ERL_AFLAGS="$HEALS_DEV_DIST" mise exec -- elixir --name oidc_demo@127.0.0.1 \
  -S mix run --no-start ../../tools/dev/oidc_demo.exs

echo
grep -h "OIDC token refused" "$work/healer.log" | sed 's/^/healer log: /' || true
