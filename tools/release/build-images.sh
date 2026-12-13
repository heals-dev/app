#!/usr/bin/env bash
# Builds the healer and heal-k8s images locally, tagged with the version
# `git describe` gives (v0.2.0, v0.2.0-3-gabc1234, -dirty with uncommitted
# changes), once for each registry namespace listed. Nothing is pushed.
#
#   tools/release/build-images.sh
#   HEALS_IMAGE_NAMESPACES="docker.io/milsiz ghcr.io/heals-dev" tools/release/build-images.sh
#   HEALS_PLATFORM=linux/amd64 tools/release/build-images.sh
#
# HEALS_IMAGE_NAMESPACES: space-separated registry namespaces (default
# docker.io/${HEALS_DOCKERHUB_ORG:-milsiz}). Docker Hub allows one level
# under a namespace, so there the images are <ns>/heals-healer and
# <ns>/heals-k8s; anywhere else (GHCR) <ns>/healer and <ns>/heal-k8s.
# .github/workflows/release-images.yml names them the same way.
#
# Prints one line per image: <ref> <image id>.
set -euo pipefail
cd "$(dirname "$0")/../.."

version="${HEALS_VERSION:-$(git describe --tags --always --dirty)}"
namespaces="${HEALS_IMAGE_NAMESPACES:-docker.io/${HEALS_DOCKERHUB_ORG:-milsiz}}"
platform=()
[ -n "${HEALS_PLATFORM:-}" ] && platform=(--platform "$HEALS_PLATFORM")

# repo NAMESPACE healer|k8s
repo() {
  case "$1" in
    docker.io/*) [ "$2" = healer ] && echo "$1/heals-healer" || echo "$1/heals-k8s" ;;
    *) [ "$2" = healer ] && echo "$1/healer" || echo "$1/heal-k8s" ;;
  esac
}

build() { # healer|k8s dockerfile
  local tags=() ns
  for ns in $namespaces; do tags+=(-t "$(repo "$ns" "$1"):$version"); done
  docker build ${platform[@]+"${platform[@]}"} -f "$2" "${tags[@]}" \
    --label org.opencontainers.image.version="$version" \
    --label org.opencontainers.image.revision="$(git rev-parse HEAD)" \
    --label org.opencontainers.image.source=https://github.com/heals-dev/app \
    --label org.opencontainers.image.licenses=Apache-2.0 \
    . >&2
  for ns in $namespaces; do
    local ref
    ref="$(repo "$ns" "$1"):$version"
    echo "$ref $(docker image inspect --format '{{.Id}}' "$ref")"
  done
}

build healer deploy/healer/Dockerfile
build k8s deploy/heal-k8s/Dockerfile
