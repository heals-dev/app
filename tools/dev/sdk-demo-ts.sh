#!/usr/bin/env bash
# The TypeScript SDK, end to end: sdk-demo.sh with sdk-ts's examples/checkout.
# Start the healer first, allowed to act on a plaintext loopback link
# (tools/dev/healer.sh --plaintext-act); it writes its signing key to
# tools/dev/keys/, which checkout pins.
#
# checkout runs with its payment gateway down: every order fails and the SDK
# reports it. The healer matches the checkout/payment_gateway_down runbook and
# sends one signed step, open_circuit, which the SDK checks and runs. After
# the grace and settle windows (about 40 s) the treatment is kept.
#
# Needs Node 22.20.0 or later (OpenSSL 3.5) and pnpm.
#
#   PORT=18081 tools/dev/sdk-demo-ts.sh      (default port 18081)
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$(pwd)
# checkout lives in the TypeScript SDK's repository, next to this one.
cd "${HEALS_SDK_TS:-../sdk-ts}"
[ -d node_modules ] || pnpm install --frozen-lockfile
pnpm run build >/dev/null
PORT="${PORT:-18081}" FAULT=gateway HEALS_HEALER="127.0.0.1:${HEALS_PROBE_LINK_PORT:-7443}" \
  HEALS_HEALER_KEY="$root/tools/dev/keys/healer.pub.json" exec node examples/checkout/main.ts
