#!/usr/bin/env bash
# Runs the healer locally: ProbeLink on 127.0.0.1:7443, HTTP ingest on
# 127.0.0.1:7480, Postgres from tools/dev/compose.yml.
#
#   tools/dev/healer.sh [--plaintext-act] [--tokenless-ingest]
#
# Off unless a demo asks for it:
#
#   --plaintext-act     a plaintext probe link may act, not only suggest
#                       (heal-demo, sdk-demo, k8s-probe). Without TLS the dev
#                       healer accepts a plaintext link on loopback, but only
#                       suggests treatments; with HEALS_TLS_CERT (see
#                       tools/dev/certs.sh) it uses mutual TLS instead.
#   --tokenless-ingest  HTTP ingest without a token. Otherwise a random token
#                       is made for this run (unless HEALS_INGEST_TOKEN or
#                       HEALS_INGEST_TOKENS is set) and kept, mode 0600, in
#                       tools/dev/keys/ingest.token, where ingest-demo.sh reads it.
#                       The token reports for patient "payments" only, the
#                       demo's patient: OTLP JSON is taken only from a token
#                       for one patient.
#
# Loopback is not only this machine's own processes: containers (kind's
# nodes, the pods in them) can reach the host's loopback through Docker
# Desktop's host.docker.internal. A plaintext link that may act, or tokenless
# ingest, lets any of them speak for a patient. Opt in only while a demo
# needs it.
set -euo pipefail
source "$(dirname "$0")/env.sh"
act=0 tokenless=0
for arg in "$@"; do
  case "$arg" in
    --plaintext-act) act=1 ;;
    --tokenless-ingest) tokenless=1 ;;
    *) echo "unknown option $arg (see the top of $0)" >&2; exit 2 ;;
  esac
done
root="$(cd "$(dirname "$0")/../.." && pwd)"

if [ -z "${HEALS_TLS_CERT:-}" ]; then
  export HEALS_INSECURE_LOOPBACK=1
  if [ "$act" = 1 ]; then
    export HEALS_INSECURE_LOOPBACK_ACT=1
    echo "healer.sh: plaintext probe link on loopback, allowed to act (DEV ONLY)" >&2
  fi
fi

if [ -z "${HEALS_INGEST_TOKEN:-}${HEALS_INGEST_TOKENS:-}" ]; then
  if [ "$tokenless" = 1 ]; then
    export HEALS_INGEST_INSECURE_LOOPBACK=1
    echo "healer.sh: tokenless HTTP ingest on loopback (DEV ONLY)" >&2
  else
    mkdir -p "$root/tools/dev/keys"
    token_file="$root/tools/dev/keys/ingest.token"
    (umask 077 && dev_random_hex 32 >"$token_file.tmp" && mv "$token_file.tmp" "$token_file")
    HEALS_INGEST_TOKENS="payments=$(cat "$token_file")"
    export HEALS_INGEST_TOKENS
    echo "healer.sh: HTTP ingest token for this run in $token_file" >&2
  fi
fi

cd "$root"
dev_db_up
cd apps/healer
mix ecto.create --quiet
mix ecto.migrate --quiet
mix run --no-halt
