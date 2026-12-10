#!/usr/bin/env bash
# Creates (or reuses) the local "heals" kind cluster and deploys the polyglot
# shop's checkout service. The cluster gets its OWN kubeconfig, so your current
# kubectl context is never changed:
#   export KUBECONFIG=~/.kube/heals-kind
set -euo pipefail
cd "$(dirname "$0")/../.."
KC="${HEALS_KUBECONFIG:-$HOME/.kube/heals-kind}"

if ! kind get clusters | grep -qx heals; then
  kind create cluster --name heals --kubeconfig "$KC" --wait 120s
fi

docker build -q -t heals/checkout:dev -f examples/polyglot-shop/checkout/Dockerfile .
kind load docker-image heals/checkout:dev --name heals
kubectl --kubeconfig "$KC" apply -f examples/polyglot-shop/k8s/checkout.yaml
kubectl --kubeconfig "$KC" -n shop rollout status deployment/checkout --timeout=120s
echo "cluster ready; kubeconfig: $KC"
