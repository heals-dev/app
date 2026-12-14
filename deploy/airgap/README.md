# heals air-gapped bundle

One tarball per release and CPU architecture,
`heals-<version>-airgap-<arch>.tar` (amd64, arm64), attached to the GitHub
release of heals-dev/app with its signature,
`heals-<version>-airgap-<arch>.tar.sigstore.json`. It holds everything an
install needs, and nothing reaches the internet once it is inside:

| Path | What |
|---|---|
| `images/<name>/` | Each image for this architecture as an OCI layout: `heals-healer` (with the `heals` CLI), `heals-k8s`, `heals-patient-zero` and `postgres` (17-alpine) |
| `index/<name>.json` | The multi-arch image index each image came from, byte for byte. Its SHA-256 is the digest that was signed (Postgres: the digest Compose and the chart pin) |
| `attestations/` | Each heals image's signed SPDX SBOM and SLSA provenance, as `cosign verify-attestation` returned them |
| `chart/heals-chart-<version>.tgz` | The Helm chart |
| `compose/` | The Compose files and their README |
| `DIGESTS` | One line per image: name, source, index digest, platform digest, tag |
| `SHA256SUMS` | Every file above |

The release workflow built the bundle only after verifying every heals
image, its attestations and the chart against its own identity, signed the
tarball keyless with that same identity, and verified that signature before
attaching it ([ADR-0015](https://github.com/heals-dev/docs/blob/main/adr/0015-signed-releases.md)).
The tarball is reproducible: `tools/release/airgap-bundle.sh <version>
<arch> <dir>` rebuilds it, byte for byte, from the public release, so its
SHA-256 can be compared with the attached one.

## 1. Verify, before carrying it across

On the connected side, with cosign 2.4 or later:

```sh
v=v0.1.1 arch=amd64     # your release and architecture
cosign verify-blob heals-$v-airgap-$arch.tar \
  --bundle heals-$v-airgap-$arch.tar.sigstore.json \
  --certificate-identity https://github.com/heals-dev/app/.github/workflows/release-images.yml@refs/tags/$v \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
sha256sum heals-$v-airgap-$arch.tar     # write it down: check it again inside
```

(macOS: `shasum -a 256` for `sha256sum`, here and below.)

Inside, the same check works without a network if you carry a Sigstore
trust root that you fetched yourself (`cosign initialize` on the connected
side, then copy `~/.sigstore`), never one that came in the bundle: the same
command with `--offline`. Or compare the tarball's SHA-256 with the one you
wrote down.

## 2. Unpack and check every file

```sh
tar -xf heals-$v-airgap-$arch.tar && cd heals-$v-airgap-$arch
sha256sum -c SHA256SUMS
```

## 3. Load the images into your registry

`skopeo copy` keeps each image's digest. With `registry.internal/heals` as
your mirror (a registry without TLS also needs `--dest-tls-verify=false`):

```sh
reg=registry.internal/heals
while read -r name src index platform tag; do
  skopeo copy --preserve-digests "oci:images/$name:$tag" "docker://$reg/$name:$tag"
done < DIGESTS
D=$PWD/DIGESTS; d() { awk -v n="$1" '$1==n{print $4}' "$D"; }   # an image's digest
```

Each image is now at `$reg/<name>@<platform digest>`, the fourth column of
`DIGESTS` (`d <name>`). Run them by that digest: the mirror holds the
platform image only, never the index, and never run them by a tag. Your
cluster's admission policy can pin those digests; the keyless signatures
stay with the public images, and the bundle's own signature covers the
digests here.

## 4. Install

**Compose** (`compose/README.md`, steps 2 to 4), from the `compose/`
folder, so `heals/` and `.env` sit next to `compose.yaml`:

```sh
cd compose
cp .env.example .env
sed -i.bak -e "s|^HEALS_HEALER_IMAGE=.*|HEALS_HEALER_IMAGE=$reg/heals-healer@$(d heals-healer)|" .env
echo "HEALS_POSTGRES_IMAGE=$reg/postgres@$(d postgres)" >>.env
set -a; . ./.env; set +a

docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:$PWD" -w "$PWD" "$HEALS_HEALER_IMAGE" \
  heals init --out heals --yes --name <the healer's DNS name> --patient <patient> --approver <you>
docker compose -f compose.yaml -f compose.operator.yaml up -d
```

`.env` keeps the mirror's images for every later `docker compose` command.
For patient_zero, the playground patient that offers `smoke_noop`, follow
`compose/README.md` "Link a probe" with `$reg/heals-patient-zero@$(d heals-patient-zero)`
as its image.

**Helm**, from the chart file:

```sh
helm install heals chart/heals-chart-${v#v}.tgz -n heals \
  --set images.healer.repository=$reg/heals-healer --set images.healer.digest=$(d heals-healer) \
  --set images.k8s.repository=$reg/heals-k8s --set images.k8s.digest=$(d heals-k8s) \
  --set images.postgres.repository=$reg/postgres --set images.postgres.digest=$(d postgres) \
  --set-json 'imagePullSecrets=[{"name":"<your pull secret>"}]' \
  ...       # the rest of heals init --k8s-namespace's helm install line
```

## 5. Check it

**Compose**, in `compose/`, your token on stdin:

```sh
docker compose exec -T healer \
  heals doctor --token-file /dev/stdin --url https://localhost:7490 --ca /etc/heals/tls/ca.crt \
  --rpc '/app/bin/healer rpc' --smoke --patient <patient> < heals/tokens/approvers/<you>.token
```

**Helm**: the `kubectl -n <ns> exec -i heals-healer-0 -c healer -- heals doctor ...`
line `heals init --k8s-namespace` printed, with `--smoke --patient <patient>`.

`--smoke` runs a real no-op heal (about 40 s) on a linked probe that offers
`smoke_noop`. The install is done when every line is `pass`.
