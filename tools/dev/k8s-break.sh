#!/usr/bin/env bash
# Breaks the checkout service on kind, waits, and prints the open incidents.
#   tools/dev/k8s-break.sh crash    a panic shortly after start: a crash loop
#   tools/dev/k8s-break.sh oom      memory grows until the container is OOM-killed
#   tools/dev/k8s-break.sh fix      back to normal
set -euo pipefail
KC="${HEALS_KUBECONFIG:-$HOME/.kube/heals-kind}"
fault="${1:-crash}"
[ "$fault" = fix ] && fault=""

kubectl --kubeconfig "$KC" -n shop set env deployment/checkout FAULT="$fault"
[ -z "$fault" ] && { kubectl --kubeconfig "$KC" -n shop rollout status deployment/checkout --timeout=120s; exit 0; }

echo "fault $fault injected; waiting 45 s for a few restarts"
sleep 45
kubectl --kubeconfig "$KC" -n shop get pods
docker exec heals-dev-postgres-1 psql -U heals -d heals_dev -c \
  "select patient, kind, source, subject, severity, signal_count from incidents where status = 'open' and patient = 'checkout' order by first_seen_at"
