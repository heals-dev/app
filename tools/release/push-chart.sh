#!/usr/bin/env bash
# The Helm chart (deploy/helm/heals) as an OCI artifact, pushed by digest
# only, so that it is tagged only once it is signed and verified
# (.github/workflows/release-images.yml, the same gate as the images):
#
#   tools/release/push-chart.sh push <repo> <version>   # prints <repo>@sha256:...
#   tools/release/push-chart.sh tag <repo>@sha256:... <version>
#
#   tools/release/push-chart.sh push docker.io/milsiz/heals-chart 0.2.0
#
# `push` packages the chart at <version> (appVersion v<version>) and pushes
# its two blobs and its manifest (Helm's media types, as `helm push` writes
# them) with no tag. `tag` puts <version> on that digest, without pushing
# anything else. Then:
#
#   helm install heals oci://docker.io/milsiz/heals-chart --version 0.2.0
#
# HEALS_INSECURE_REGISTRY=1: plain HTTP to the registry (a local registry:2
# on 127.0.0.1 only). Needs helm, oras and jq.
set -euo pipefail
cd "$(dirname "$0")/../.."

oras_flags=()
[ "${HEALS_INSECURE_REGISTRY:-0}" = 1 ] && oras_flags+=(--plain-http)

case "${1:-}" in
  push)
    repo="${2:?push <repo> <version>}" version="${3:?push <repo> <version>}"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || { echo "not a chart version: $version" >&2; exit 2; }
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    helm package deploy/helm/heals --version "$version" --app-version "v$version" -d "$tmp" >/dev/null
    tgz="$(ls "$tmp"/*.tgz)"
    # The config blob is the chart's Chart.yaml as JSON, as helm push makes it.
    helm show chart "$tgz" | yq -o=json -I=0 . >"$tmp/config.json"
    config_type=application/vnd.cncf.helm.config.v1+json
    layer_type=application/vnd.cncf.helm.chart.content.v1.tar+gzip
    digest() { echo "sha256:$(shasum -a 256 "$1" | cut -d' ' -f1)"; }
    size() { wc -c <"$1" | tr -d ' '; }
    oras blob push ${oras_flags[@]+"${oras_flags[@]}"} "$repo@$(digest "$tmp/config.json")" "$tmp/config.json" >/dev/null
    oras blob push ${oras_flags[@]+"${oras_flags[@]}"} "$repo@$(digest "$tgz")" "$tgz" >/dev/null
    jq -n -c \
      --arg ct "$config_type" --arg cd "$(digest "$tmp/config.json")" --argjson cs "$(size "$tmp/config.json")" \
      --arg lt "$layer_type" --arg ld "$(digest "$tgz")" --argjson ls "$(size "$tgz")" \
      '{schemaVersion: 2, mediaType: "application/vnd.oci.image.manifest.v1+json",
        config: {mediaType: $ct, digest: $cd, size: $cs},
        layers: [{mediaType: $lt, digest: $ld, size: $ls}]}' >"$tmp/manifest.json"
    manifest="$(digest "$tmp/manifest.json")"
    oras manifest push ${oras_flags[@]+"${oras_flags[@]}"} --media-type application/vnd.oci.image.manifest.v1+json \
      "$repo@$manifest" "$tmp/manifest.json" >/dev/null
    echo "$repo@$manifest"
    ;;
  tag)
    ref="${2:?tag <repo>@sha256:... <version>}" version="${3:?tag <repo>@sha256:... <version>}"
    [[ "$ref" == *@sha256:* ]] || { echo "tag a digest, not $ref" >&2; exit 2; }
    oras tag ${oras_flags[@]+"${oras_flags[@]}"} "$ref" "$version" >/dev/null
    echo "${ref%@*}:$version -> ${ref#*@}"
    ;;
  *)
    sed -n '2,/^set -euo/p' "$0" | sed '$d' >&2
    exit 2
    ;;
esac
