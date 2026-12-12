#!/usr/bin/env bash
# The first heal, end to end. Start the healer first, allowed to act on a
# plaintext loopback link (tools/dev/healer.sh --plaintext-act); it writes its signing key to tools/dev/keys/, which patient zero pins.
#
# Patient zero gets a poison order: its orders supervisor gives up. The healer
# matches the runbook, the policy gate allows it, and two signed steps run in
# the probe: quarantine the order, restart the subtree. After the settle
# window (30 s) the treatment is kept, or rolled back.
#
# Then: tools/dev/see.sh shows the incident; the treatment and its intent log
# are in the treatments and intent_log tables.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$(dirname "$0")/../patients/patient_zero"
mix run ../../tools/dev/heal_demo.exs
