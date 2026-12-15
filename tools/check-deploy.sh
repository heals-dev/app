#!/usr/bin/env bash
# Checks deploy/compose, deploy/helm/heals and deploy/examples without images
# or a cluster:
# helm lint and helm template with each ci/*-values.yaml, kubeconform on the
# result (when installed), the chart's heal-k8s RBAC rules against
# probes/heal_k8s/deploy/rbac.yaml (yq), and docker compose config.
set -euo pipefail
cd "$(dirname "$0")/.."
chart=deploy/helm/heals
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for values in "$chart"/ci/*-values.yaml; do
  name=$(basename "$values" -values.yaml)
  helm lint --strict "$chart" -f "$values" >/dev/null
  helm template t "$chart" -n heals -f "$values" >"$tmp/$name.yaml"
  if command -v kubeconform >/dev/null; then
    kubeconform -strict -summary -kubernetes-version 1.33.0 -schema-location default \
      -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
      "$tmp/$name.yaml"
  else
    echo "kubeconform not installed: schemas not checked"
  fi
  echo "helm $name: ok"
done

# The sample manifests.
if command -v kubeconform >/dev/null; then
  kubeconform -strict -summary -kubernetes-version 1.33.0 deploy/examples/*.yaml
fi

# What the values say reaches the manifests.
y() { yq "$2" "$tmp/$1.yaml"; }
[ "$(y full 'select(.kind == "Service" and (.metadata.name | test("-headless$"))) | .spec.sessionAffinity')" = None ] ||
  { echo "the headless Service must say sessionAffinity: None (else the API server warns)" >&2; exit 1; }
args() { y "$1" 'select(.kind == "Deployment") | .spec.template.spec.containers[0].args[]' | grep -c -- --offer-smoke || true; }
[ "$(args full)" = 1 ] && [ "$(args external-db)" = 0 ] ||
  { echo "healK8s.offerSmoke must set heal-k8s --offer-smoke (and only it)" >&2; exit 1; }
# No database chosen, or both: the chart refuses, naming the value to set.
for db in "" "--set database.bundled.enabled=true --set database.external.enabled=true"; do
  # shellcheck disable=SC2086
  if out=$(helm template t "$chart" -n heals --set-json 'healK8s.patients={"p":["ns"]}' $db 2>&1); then
    echo "helm template rendered with database '$db'" >&2; exit 1
  fi
  grep -q "database.bundled.enabled=true" <<<"$out" ||
    { echo "no hint at database.bundled.enabled=true: $out" >&2; exit 1; }
done
# healer.policy.configMap: mounted at /etc/heals/policy.json and named by
# HEALS_POLICY_FILE; without it, HEALS_POLICY_FILE is empty (none).
# The policy public key comes from the keys Secret, apart from the policy.
env_of() { y "$1" "select(.kind == \"StatefulSet\") | .spec.template.spec.containers[0].env[] | select(.name == \"$2\") | .value"; }
sources() { y "$1" 'select(.kind == "StatefulSet") | .spec.template.spec.volumes[] | select(.name == "config") | .projected.sources[] | (.configMap // .secret) as $s | $s.name + ":" + ([$s.items[].path] | join(","))' | tr '\n' ' '; }
[ "$(env_of full HEALS_POLICY_FILE)" = /etc/heals/policy.json ] &&
  [ "$(env_of full HEALS_POLICY_PUBKEY)" = /etc/heals/policy.pub.json ] &&
  grep -q "heals-healer-policy:policy.json,policy.json.sig " <<<"$(sources full)" &&
  grep -q "heals-healer-keys:policy.pub.json " <<<"$(sources full)" &&
  [ "$(env_of external-db HEALS_POLICY_FILE)" = "" ] && [ "$(env_of external-db HEALS_POLICY_PUBKEY)" = "" ] &&
  ! grep -q "policy" <<<"$(sources external-db)" ||
  { echo "healer.policy.configMap must mount the policy, its signature and key and set HEALS_POLICY_FILE and HEALS_POLICY_PUBKEY (empty without it)" >&2; exit 1; }
# healer.approvalWebhooks.secret: its key mounted at
# /etc/heals/approval-webhooks.json and named by HEALS_APPROVAL_WEBHOOKS_FILE;
# without it, neither.
[ "$(env_of full HEALS_APPROVAL_WEBHOOKS_FILE)" = /etc/heals/approval-webhooks.json ] &&
  grep -q "heals-approval-webhooks:approval-webhooks.json " <<<"$(sources full)" &&
  [ "$(env_of external-db HEALS_APPROVAL_WEBHOOKS_FILE)" = "" ] &&
  ! grep -q "approval-webhooks" <<<"$(sources external-db)" ||
  { echo "healer.approvalWebhooks.secret must mount the webhooks file and set HEALS_APPROVAL_WEBHOOKS_FILE (neither without it)" >&2; exit 1; }
# networkPolicy.cilium: a CiliumNetworkPolicy for heal-k8s to the API
# server; database.bundled.securityContext reaches Postgres only.
cnp() { y "$1" 'select(.kind == "CiliumNetworkPolicy") | .spec.egress[0].toEntities[0]'; }
aa() { y "$1" "select(.kind == \"StatefulSet\") | .spec.template.spec.$2.securityContext.appArmorProfile.type"; }
[ "$(cnp full)" = kube-apiserver ] && [ "$(cnp external-db)" = "" ] ||
  { echo "networkPolicy.cilium must make the heal-k8s CiliumNetworkPolicy (and only it)" >&2; exit 1; }
[ "$(aa full 'initContainers[0]')" = Unconfined ] && [ "$(aa full 'containers[0]')" = null ] ||
  { echo "database.bundled.securityContext must reach the Postgres container only" >&2; exit 1; }
echo "values: offerSmoke, the headless Service, the database choice, the policy file, the approval webhooks, cilium, the Postgres securityContext"

# The same rules, role by role, as the reference manifest. Its optional
# ciliumendpoints rule is commented out there; the full values turn it on
# (healK8s.networkPolicyCheck: cilium), so it is checked on its own.
rules() { yq -o=json -I=0 "select(.kind == \"ClusterRole\" and (.metadata.name | test(\"$2\$\"))) | .rules | map(select(.apiGroups[0] != \"cilium.io\"))" "$1"; }
for role in watch remedies; do
  if [ "$(rules "$tmp/full.yaml" "-$role")" != "$(rules probes/heal_k8s/deploy/rbac.yaml "-$role")" ]; then
    echo "heal-k8s-$role: the chart's rules differ from probes/heal_k8s/deploy/rbac.yaml" >&2
    exit 1
  fi
done
ceps() { yq -o=json -I=0 'select(.kind == "ClusterRole" and (.metadata.name | test("-remedies$"))) | .rules[] | select(.apiGroups[0] == "cilium.io")' "$tmp/$1.yaml"; }
[ "$(ceps full)" = '{"apiGroups":["cilium.io"],"resources":["ciliumendpoints"],"verbs":["get"]}' ] && [ "$(ceps external-db)" = "" ] ||
  { echo "healK8s.networkPolicyCheck=cilium must grant get on ciliumendpoints (and only it)" >&2; exit 1; }
echo "rbac: same rules as probes/heal_k8s/deploy/rbac.yaml, plus ciliumendpoints with networkPolicyCheck=cilium"

# compose.yaml with a stand-in heals init folder.
mkdir -p "$tmp/heals/healer/tls" "$tmp/heals/healer/keys" "$tmp/heals/db"
for f in healer.env db/password healer/tls/healer.crt healer/tls/healer.key healer/tls/ca.crt \
  healer/keys/healer.key.json healer/approvers.json healer/policy.json \
  healer/policy.json.sig healer/policy.pub.json; do : >"$tmp/heals/$f"; done
HEALS_DIR="$tmp/heals" HEALS_HEALER_IMAGE=docker.io/milsiz/heals-healer@sha256:0000000000000000000000000000000000000000000000000000000000000001 \
  docker compose -f deploy/compose/compose.yaml -f deploy/compose/compose.operator.yaml config --quiet
echo "compose: ok"
