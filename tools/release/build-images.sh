#!/usr/bin/env bash
# Builds the healer (with and without the agents), heal-k8s and patient_zero images locally, tagged with the version
# `git describe` gives (v0.2.0, v0.2.0-3-gabc1234, -dirty with uncommitted
# changes), once for each registry namespace listed. Nothing is pushed.
#
#   tools/release/build-images.sh
#   HEALS_IMAGE_NAMESPACES="docker.io/milsiz ghcr.io/heals-dev" tools/release/build-images.sh
#   HEALS_PLATFORM=linux/amd64 tools/release/build-images.sh
#
# HEALS_IMAGE_NAMESPACES: space-separated registry namespaces (default
# docker.io/${HEALS_DOCKERHUB_ORG:-milsiz}). Docker Hub allows one level
# under a namespace, so there the images are <ns>/heals-healer,
# <ns>/heals-k8s and <ns>/heals-patient-zero; anywhere else (GHCR)
# <ns>/healer, <ns>/heal-k8s and <ns>/patient-zero.
# .github/workflows/release-images.yml names them the same way.
#
# Prints one line per image: <ref> <image id>.
set -euo pipefail
cd "$(dirname "$0")/../.."

version="${HEALS_VERSION:-$(git describe --tags --always --dirty)}"
namespaces="${HEALS_IMAGE_NAMESPACES:-docker.io/${HEALS_DOCKERHUB_ORG:-milsiz}}"
platform=()
[ -n "${HEALS_PLATFORM:-}" ] && platform=(--platform "$HEALS_PLATFORM")

# repo NAMESPACE healer|healer-agents|k8s|patient-zero
repo() {
  case "$1:$2" in
    docker.io/*:healer) echo "$1/heals-healer" ;;
    docker.io/*:healer-agents) echo "$1/heals-healer-agents" ;;
    docker.io/*:k8s) echo "$1/heals-k8s" ;;
    docker.io/*:patient-zero) echo "$1/heals-patient-zero" ;;
    *:healer) echo "$1/healer" ;;
    *:healer-agents) echo "$1/healer-agents" ;;
    *:k8s) echo "$1/heal-k8s" ;;
    *:patient-zero) echo "$1/patient-zero" ;;
    *) echo "unknown component: $2" >&2; exit 1 ;;
  esac
}

build() { # healer|healer-agents|k8s|patient-zero dockerfile [docker build args]
  local component="$1" dockerfile="$2" tags=() ns
  shift 2
  for ns in $namespaces; do tags+=(-t "$(repo "$ns" "$component"):$version"); done
  docker build ${platform[@]+"${platform[@]}"} -f "$dockerfile" "${tags[@]}" "$@" \
    --build-arg HEALS_VERSION="$version" \
    --label org.opencontainers.image.version="$version" \
    --label org.opencontainers.image.revision="$(git rev-parse HEAD)" \
    --label org.opencontainers.image.source=https://github.com/heals-dev/app \
    --label org.opencontainers.image.licenses=Apache-2.0 \
    . >&2
  for ns in $namespaces; do
    local ref
    ref="$(repo "$ns" "$component"):$version"
    echo "$ref $(docker image inspect --format '{{.Id}}' "$ref")"
  done
}

build healer deploy/healer/Dockerfile
build healer-agents deploy/healer/Dockerfile --build-arg HEALS_APP=heal_agents
build k8s deploy/heal-k8s/Dockerfile
build patient-zero deploy/patient-zero/Dockerfile
