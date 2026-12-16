#!/usr/bin/env bash
# The air-gapped bundle of a release, for one CPU architecture:
#
#   tools/release/airgap-bundle.sh <version> <arch> <out-dir>
#   tools/release/airgap-bundle.sh v0.1.1 amd64 dist     # dist/heals-v0.1.1-airgap-amd64.tar
#
# It packs, from the published release and only after checking it:
#
#   images/<name>/        each image for <arch> as an OCI layout (skopeo),
#                         by the platform digest of the release's index:
#                         heals-healer, heals-k8s, heals-patient-zero, and
#                         the Postgres image the Compose file and the chart pin
#   index/<name>.json     the multi-arch image index each came from, byte for
#                         byte: its SHA-256 is the digest that was verified
#   attestations/         the images' signed SBOM (SPDX) and SLSA provenance,
#                         as cosign verify-attestation returned them
#   chart/                the Helm chart .tgz, signed and verified as such
#   compose/              deploy/compose at this release
#   DIGESTS               one line per image: name, source, index digest,
#                         platform digest, tag (its name in the OCI layout)
#   README.md             how to verify and load it (deploy/airgap/README.md)
#   SHA256SUMS            every file above
#
# Checks before anything is packed: each heals image's index, the chart, and
# the attestations verify keyless against the release workflow's identity
# on this tag (ADR-0015); Postgres' index hashes to the digest the Compose
# file pins; each platform image copied keeps its digest.
#
# The release workflow signs the tarball keyless (cosign sign-blob --bundle),
# verifies that signature, and only then attaches both to the GitHub
# release. Needs skopeo, cosign, oras, jq.
#
# HEALS_NAMESPACE: where the images are (default docker.io/milsiz).
# HEALS_IDENTITY: the signer to require (default the release workflow on
# refs/tags/<version> in heals-dev/app).
set -euo pipefail
cd "$(dirname "$0")/../.."

version="${1:?usage: airgap-bundle.sh <version> <arch> <out-dir>}"
arch="${2:?usage: airgap-bundle.sh <version> <arch> <out-dir>}"
out="${3:?usage: airgap-bundle.sh <version> <arch> <out-dir>}"
[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || { echo "not a release tag: $version" >&2; exit 2; }
case "$arch" in amd64 | arm64) ;; *) echo "arch is amd64 or arm64: $arch" >&2; exit 2 ;; esac

ns="${HEALS_NAMESPACE:-docker.io/milsiz}"
identity="${HEALS_IDENTITY:-https://github.com/heals-dev/app/.github/workflows/release-images.yml@refs/tags/$version}"
check=(--certificate-identity "$identity" --certificate-oidc-issuer https://token.actions.githubusercontent.com)

name="heals-$version-airgap-$arch"
mkdir -p "$out"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
b="$work/$name"
mkdir -p "$b/images" "$b/index" "$b/attestations" "$b/chart" "$b/compose"

sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# A command's stderr only when it fails (cosign lists its checks there).
quiet() { "$@" 2>"$work/err" || { cat "$work/err" >&2; return 1; }; }

# A registry read, tried up to 5 times (a registry's rate limit or a passing
# error), 10 s, 20 s, 40 s, 80 s apart. Its output is passed on only from the
# attempt that succeeded, byte for byte (digests are taken of it).
retry() {
  local n=1 wait=10 out
  out="$(mktemp)"
  until "$@" >"$out"; do
    [ "$n" -ge 5 ] && { rm -f "$out"; return 1; }
    echo "retrying in ${wait}s: $1 $2" >&2
    sleep "$wait"; n=$((n + 1)); wait=$((wait * 2))
  done
  cat "$out"; rm -f "$out"
}

# The image index behind a reference, saved byte for byte; prints its digest.
index_of() { # <ref> <file>
  retry skopeo inspect --raw "docker://$1" >"$2"
  jq -e '.manifests | length > 0' "$2" >/dev/null || { echo "$1: not an image index" >&2; return 1; }
  echo "sha256:$(sha "$2")"
}

# The digest, in an index, of the linux/<arch> image.
platform_of() { # <index file>
  jq -r --arg a "$arch" '[.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a
    and ((.platform.variant // "") | IN("", "v8")))][0].digest // empty' "$1"
}

# Copies the platform image into an OCI layout and checks its digest held.
copy() { # <repo> <platform digest> <name> <tag>
  retry skopeo copy --quiet --preserve-digests "docker://$1@$2" "oci:$b/images/$3:$4"
  local got
  got="$(jq -r --arg t "$4" '.manifests[] | select(.annotations["org.opencontainers.image.ref.name"] == $t) | .digest' "$b/images/$3/index.json")"
  [ "$got" = "$2" ] || { echo "$3: copied as $got, not $2" >&2; return 1; }
  # The layout's index.json in one form whatever skopeo wrote (versions
  # differ in its fields), so the tarball is the same wherever it is built.
  jq -c '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json", manifests: .manifests}' \
    "$b/images/$3/index.json" >"$work/index.json"
  mv "$work/index.json" "$b/images/$3/index.json"
}

: >"$b/DIGESTS"
for img in heals-healer heals-k8s heals-patient-zero; do
  idx="$(index_of "$ns/$img:$version" "$b/index/$img.json")"
  retry quiet cosign verify "${check[@]}" "$ns/$img@$idx" >/dev/null
  retry quiet cosign verify-attestation --type spdxjson "${check[@]}" "$ns/$img@$idx" >"$b/attestations/$img.spdx.intoto.jsonl"
  retry quiet cosign verify-attestation --type slsaprovenance1 "${check[@]}" "$ns/$img@$idx" >"$b/attestations/$img.slsa.intoto.jsonl"
  plat="$(platform_of "$b/index/$img.json")"
  [ -n "$plat" ] || { echo "$img: no linux/$arch image" >&2; exit 1; }
  copy "$ns/$img" "$plat" "$img" "$version"
  echo "$img $ns/$img:$version $idx $plat $version" >>"$b/DIGESTS"
  echo "packed $img: index $idx, linux/$arch $plat (signature, SBOM, provenance verified)"
done

# Postgres, by the digest the Compose file pins (the chart pins the same).
# shellcheck disable=SC2016 # a literal ${HEALS_POSTGRES_IMAGE:-...} in the file
pg_ref="$(sed -n 's/^ *image: \${HEALS_POSTGRES_IMAGE:-\(docker.io\/library\/postgres@sha256:[0-9a-f]\{64\}\)}$/\1/p' deploy/compose/compose.yaml)"
[ -n "$pg_ref" ] || { echo "no pinned Postgres image in deploy/compose/compose.yaml" >&2; exit 1; }
chart_pg="$(sed -n '/^  postgres:/,/^  [a-z]/s/^ *digest: \(sha256:[0-9a-f]\{64\}\)$/\1/p' deploy/helm/heals/values.yaml)"
[ "$chart_pg" = "${pg_ref#*@}" ] || { echo "the chart pins Postgres $chart_pg, Compose ${pg_ref#*@}" >&2; exit 1; }
pg_idx="$(index_of "$pg_ref" "$b/index/postgres.json")"
[ "$pg_idx" = "${pg_ref#*@}" ] || { echo "postgres: index is $pg_idx, pinned ${pg_ref#*@}" >&2; exit 1; }
pg_plat="$(platform_of "$b/index/postgres.json")"
[ -n "$pg_plat" ] || { echo "postgres: no linux/$arch image" >&2; exit 1; }
copy docker.io/library/postgres "$pg_plat" postgres 17-alpine
echo "postgres ${pg_ref} $pg_idx $pg_plat 17-alpine" >>"$b/DIGESTS"
echo "packed postgres: index $pg_idx (the pinned digest), linux/$arch $pg_plat"

# The chart: its manifest's digest is what the release signed.
cv="${version#v}"
chart_digest="$(retry skopeo inspect --raw "docker://$ns/heals-chart:$cv" | shasum -a 256 | cut -d' ' -f1)"
retry quiet cosign verify --new-bundle-format=false "${check[@]}" "$ns/heals-chart@sha256:$chart_digest" >/dev/null
# Its one layer is the .tgz (oras checks the blob against its digest).
layer="$(retry oras manifest fetch "$ns/heals-chart@sha256:$chart_digest" \
  | jq -er '[.layers[] | select(.mediaType == "application/vnd.cncf.helm.chart.content.v1.tar+gzip")] | if length == 1 then .[0].digest else error("not one chart layer") end')"
retry oras blob fetch --output "$b/chart/heals-chart-$cv.tgz" "$ns/heals-chart@$layer"
[ "sha256:$(sha "$b/chart/heals-chart-$cv.tgz")" = "$layer" ] || { echo "chart: blob is not $layer" >&2; exit 1; }
echo "packed heals-chart $cv: sha256:$chart_digest (signature verified)"

cp deploy/compose/compose.yaml deploy/compose/compose.operator.yaml deploy/compose/.env.example deploy/compose/README.md "$b/compose/"
cp deploy/airgap/README.md "$b/README.md"

(cd "$b" && find . -type f | LC_ALL=C sort | sed 's|^\./||' | xargs shasum -a 256 >"$work/SHA256SUMS")
mv "$work/SHA256SUMS" "$b/SHA256SUMS"

# A reproducible tar: sorted, fixed owner and times.
tar_flags=(--owner=0 --group=0 --numeric-owner --mtime=@0 --sort=name)
tar="${TAR:-tar}"
grep -q GNU <<<"$("$tar" --version 2>/dev/null)" || { echo "needs GNU tar (TAR=gtar on macOS)" >&2; exit 1; }
"$tar" "${tar_flags[@]}" -C "$work" -cf "$out/$name.tar" "$name"
echo "$out/$name.tar ($(du -h "$out/$name.tar" | cut -f1))"
