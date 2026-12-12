#!/usr/bin/env bash
# The Go SDK, end to end. Start the healer first, allowed to act on a
# plaintext loopback link (tools/dev/healer.sh --plaintext-act); it
# writes its signing key to tools/dev/keys/, which checkout pins.
#
# checkout runs with its payment gateway down: every order fails and the SDK
# reports it. The healer matches the checkout/payment_gateway_down runbook and
# sends one signed step, open_circuit, which the SDK checks and runs: payments
# go to the fallback queue and orders succeed again. After the grace and settle
# windows (about 40 s) the treatment is kept.
#
#   PORT=18080 tools/dev/sdk-demo.sh      (default port 18080)
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$(pwd)
# checkout lives in the Go SDK's repository, next to this one.
cd "${HEALS_SDK_GO:-../sdk-go}"
PORT="${PORT:-18080}" FAULT=gateway HEALS_HEALER="127.0.0.1:${HEALS_PROBE_LINK_PORT:-7443}" \
  HEALS_HEALER_KEY="$root/tools/dev/keys/healer.pub.json" exec go run ./examples/checkout
