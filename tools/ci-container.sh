#!/usr/bin/env bash
# Runs tools/ci.sh for Mix projects inside the pinned Elixir image, the way CI
# does: Erlang/OTP 28.5.0.10 linked against OpenSSL 3.5, which the post-quantum
# TLS group and ML-DSA need (Ubuntu 24.04's OpenSSL 3.0 has neither).
#
#   tools/ci-container.sh libs/heal_protocol [more projects]
#
# The healer's tests need Postgres on localhost: CI shares the runner's network
# (Postgres on 5433); locally pass HEALS_CI_NETWORK=container:heals-dev-postgres-1
# with HEALS_DB_PORT=5432 to share the dev database's network instead.
set -euo pipefail
cd "$(dirname "$0")/.."

# elixir:1.20.5-otp-28 (Debian 13, OTP 28.5.0.10, OpenSSL 3.5.10)
image="elixir@sha256:f24f6348953c1e7d2df22cf33c8290f1471c759fa081d2f8f7d21e7556d8e396"

exec docker run --rm \
  --network "${HEALS_CI_NETWORK:-host}" \
  -e MIX_ENV=test -e HEALS_DB_PORT="${HEALS_DB_PORT:-5433}" -e GITHUB_ACTIONS \
  -e MIX_HOME=/work/.ci/mix -e HEX_HOME=/work/.ci/hex \
  -v "$PWD:/work" -w /work \
  "$image" \
  bash -c 'mix local.hex --force --if-missing >/dev/null && mix local.rebar --force --if-missing >/dev/null && tools/ci.sh "$@"' ci "$@"
