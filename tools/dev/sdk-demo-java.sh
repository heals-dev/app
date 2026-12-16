#!/usr/bin/env bash
# The Java SDK, end to end: sdk-demo.sh with sdk-java's examples/checkout.
# Start the healer first, allowed to act on a plaintext loopback link
# (tools/dev/healer.sh --plaintext-act); it writes its signing key to
# tools/dev/keys/, which checkout pins.
#
# checkout runs with its payment gateway down: every order fails and the SDK
# reports it. The healer matches the checkout/payment_gateway_down runbook and
# sends one signed step, open_circuit, which the SDK checks and runs. After
# the grace and settle windows (about 40 s) the treatment is kept.
#
# Needs Java 21 or later.
#
#   PORT=18082 tools/dev/sdk-demo-java.sh      (default port 18082)
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$(pwd)
# checkout lives in the Java SDK's repository, next to this one.
cd "${HEALS_SDK_JAVA:-../sdk-java}"
./mvnw -B -q -DskipTests package
./mvnw -B -q dependency:build-classpath -Dmdep.includeScope=runtime -Dmdep.outputFile=target/classpath.txt >/dev/null
PORT="${PORT:-18082}" FAULT=gateway HEALS_HEALER="127.0.0.1:${HEALS_PROBE_LINK_PORT:-7443}" \
  HEALS_HEALER_KEY="$root/tools/dev/keys/healer.pub.json" \
  exec java -cp "target/classes:$(cat target/classpath.txt)" examples/checkout/Checkout.java
