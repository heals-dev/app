#!/usr/bin/env bash
# The heals protocol is defined here (protocol/heals/v1/probe.proto) and its
# behaviour pinned by protocol/conformance/vectors.json. Each SDK lives in its
# own repository, next to this one, and carries its own copy of both so it can
# be published on its own (pkg.go.dev, PyPI, crates.io, npm, Maven Central).
#
#   tools/sync-sdks.sh          copy the proto and vectors into each SDK, regenerate
#   tools/sync-sdks.sh --check  only report SDKs whose copies differ (exit 1)
set -euo pipefail
cd "$(dirname "$0")/.."
proto=protocol/heals/v1/probe.proto
vectors=protocol/conformance/vectors.json
check=false
[ "${1:-}" = "--check" ] && check=true
status=0

# repo  proto destination  vectors destination  regenerate command
targets=(
  "../sdk-go|proto/heals/v1/probe.proto|internal/admission/testdata/vectors.json|./gen.sh"
  "../sdk-py|proto/heals/v1/probe.proto|tests/testdata/vectors.json|./gen.sh"
  "../sdk-rs|proto/heals/v1/probe.proto|tests/data/vectors.json|true"
  "../sdk-ts|proto/heals/v1/probe.proto|tests/testdata/vectors.json|./gen.sh"
  "../sdk-java|proto/heals/v1/probe.proto|src/test/resources/vectors.json|./gen.sh"
)

for t in "${targets[@]}"; do
  IFS='|' read -r repo dproto dvectors regen <<<"$t"
  if [ ! -d "$repo" ]; then
    echo "skip $repo: not checked out next to app"
    continue
  fi
  for pair in "$proto:$dproto" "$vectors:$dvectors"; do
    src=${pair%%:*} dst="$repo/${pair#*:}"
    if $check; then
      if ! cmp -s "$src" "$dst"; then echo "out of date: $dst"; status=1; fi
    else
      mkdir -p "$(dirname "$dst")" && cp "$src" "$dst"
    fi
  done
  if ! $check; then
    (cd "$repo" && $regen >/dev/null) && echo "synced $repo"
  fi
done
exit $status
