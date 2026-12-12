#!/usr/bin/env bash
# Runs heal-k8s against the local heals kind cluster, streaming to the local
# healer. To let it act over plaintext: tools/dev/healer.sh --plaintext-act
# (or both with the certificates from tools/dev/certs.sh).
# HEALS_PATIENTS maps each patient to its namespaces; the demo checkout lives in "shop".
set -euo pipefail
cd "$(dirname "$0")/../../probes/heal_k8s"
exec go run ./cmd/heal-k8s --kubeconfig "${HEALS_KUBECONFIG:-$HOME/.kube/heals-kind}" --healer "127.0.0.1:${HEALS_PROBE_LINK_PORT:-7443}" \
  --healer-key "$(cd ../.. && pwd)/tools/dev/keys/healer.pub.json" \
  --patients "${HEALS_PATIENTS:-checkout=shop}" "$@"
