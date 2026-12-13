#!/usr/bin/env bash
# Key-based signing, for air-gapped bundles and local testing. Published
# images are signed keyless from GitHub Actions instead
# (.github/workflows/release-images.yml).
#
# For an image already in a registry: an SPDX SBOM (syft), a cosign
# signature of the image's digest, and the SBOM as a signed attestation,
# all with the key COSIGN_KEY names (a file, or any cosign key ref:
# env://, k8s://, a KMS URI; a password-protected key reads COSIGN_PASSWORD).
# Then it verifies both with the public key, if COSIGN_PUBLIC_KEY or
# <COSIGN_KEY minus .key>.pub names one.
#
#   COSIGN_KEY=cosign.key tools/release/sign-and-sbom.sh <registry>/<repo>@sha256:<digest> [...]
#
# A tag is resolved to its digest first (with `docker buildx imagetools`),
# so what is signed is the bytes, not a name that can move.
#
#   HEALS_SBOM_DIR        where SBOMs are written (default dist/sbom)
#   HEALS_INSECURE_REGISTRY=1  plain HTTP to the registry (a local registry:2
#                         on 127.0.0.1 only; never for a real registry)
#   HEALS_TLOG=1          also record in the public Rekor log (off: an
#                         air-gapped key needs no network beyond the registry)
#
# Needs syft and cosign (brew install syft cosign).
set -euo pipefail
cd "$(dirname "$0")/../.."

[ $# -ge 1 ] || { sed -n '2,/^set -euo/p' "$0" | sed '$d' >&2; exit 2; }
: "${COSIGN_KEY:?set COSIGN_KEY to the signing key (cosign generate-key-pair)}"
command -v syft >/dev/null || { echo "syft not found: brew install syft" >&2; exit 1; }
command -v cosign >/dev/null || { echo "cosign not found: brew install cosign" >&2; exit 1; }

out="${HEALS_SBOM_DIR:-dist/sbom}"
mkdir -p "$out"
pub="${COSIGN_PUBLIC_KEY:-${COSIGN_KEY%.key}.pub}"

flags=(--yes)
verify_flags=()
syft_env=()
if [ "${HEALS_INSECURE_REGISTRY:-0}" = 1 ]; then
  flags+=(--allow-http-registry --allow-insecure-registry)
  verify_flags+=(--allow-http-registry --allow-insecure-registry)
  syft_env+=(SYFT_REGISTRY_INSECURE_USE_HTTP=true)
fi
# Without HEALS_TLOG, a signing config that names no service (no Rekor, no
# timestamp authority): nothing leaves for the public good instances.
if [ "${HEALS_TLOG:-0}" != 1 ]; then
  offline="$(mktemp)"
  trap 'rm -f "$offline"' EXIT
  cosign signing-config create --out "$offline"
  flags+=(--signing-config "$offline")
  verify_flags+=(--insecure-ignore-tlog=true)
fi

# digest_ref REF: REF pinned to its digest.
digest_ref() {
  case "$1" in
    *@sha256:*) echo "$1" ;;
    *)
      local digest
      digest="$(docker buildx imagetools inspect --format '{{json .Manifest.Digest}}' "$1" | tr -d '"')"
      [[ "$digest" == sha256:* ]] || { echo "can't resolve $1 to a digest" >&2; exit 1; }
      echo "${1%:*}@$digest"
      ;;
  esac
}

for ref in "$@"; do
  pinned="$(digest_ref "$ref")"
  name="$(echo "${pinned%@*}" | tr '/:' '__')"
  sbom="$out/$name.spdx.json"

  echo "==> $pinned" >&2
  env ${syft_env[@]+"${syft_env[@]}"} syft scan "registry:$pinned" -o "spdx-json=$sbom" -q
  cosign sign --key "$COSIGN_KEY" "${flags[@]}" "$pinned"
  cosign attest --key "$COSIGN_KEY" "${flags[@]}" --type spdxjson --predicate "$sbom" "$pinned"

  if [ -f "$pub" ]; then
    cosign verify --key "$pub" ${verify_flags[@]+"${verify_flags[@]}"} "$pinned" >/dev/null
    cosign verify-attestation --key "$pub" --type spdxjson ${verify_flags[@]+"${verify_flags[@]}"} "$pinned" >/dev/null
    echo "verified: signature and SBOM attestation of $pinned ($sbom)" >&2
  else
    echo "signed $pinned; no public key at $pub to verify with" >&2
  fi
  echo "$pinned $sbom"
done
