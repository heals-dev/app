#!/usr/bin/env bash
# Creates a local development CA and certificates for mTLS between probes and
# the healer, in tools/dev/certs/ (git-ignored). DEV ONLY.
#
# HEALS_CERT_ALG=mldsa87 (CNSA 2.0, needs OpenSSL 3.5+) or p384 (default:
# P-384 keys, SHA-384 signatures; CNSA 1.0). NSA PP-26-4956.
#   ca.crt                      the CA that probes and healer trust
#   healer.crt/.key             server certificate for localhost and 127.0.0.1,
#                               naming spiffe://heals.dev/healer (probes require it)
#   patient-<name>.crt/.key     a probe for one patient (spiffe://heals.dev/patient/<name>)
#   probe-k8s.crt/.key          the Kubernetes operator (spiffe://heals.dev/probe/k8s)
#
#   tools/dev/certs.sh [patient ...]     default patients: patient_zero
#   HEALS_CERT_ALG=mldsa87 tools/dev/certs.sh   (remove certs/ to switch algorithms)
set -euo pipefail
# Keys (the CA key too) are created readable by their owner only, from the
# first byte: no other local user can read one and issue certificates.
umask 077
cd "$(dirname "$0")"
mkdir -p certs && cd certs
patients=("${@:-patient_zero}")
alg="${HEALS_CERT_ALG:-p384}"

newkey() { # file
  case "$alg" in
    p384) openssl ecparam -name secp384r1 -genkey -noout -out "$1" ;;
    # Seed-only keys: the form Go (crypto/x509) reads; OTP reads it too.
    mldsa87) openssl genpkey -algorithm ML-DSA-87 -provparam ml-dsa.output_formats=seed-only -out "$1" ;;
    *) echo "HEALS_CERT_ALG must be p384 or mldsa87" >&2; exit 1 ;;
  esac
}
# ML-DSA signs the message itself: no separate digest.
digest() { [ "$alg" = p384 ] && echo -sha384 || true; }

if [ ! -f ca.key ]; then
  newkey ca.key
  openssl req -x509 -new -key ca.key $(digest) -days 365 -subj "/CN=heals dev CA" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -out ca.crt
fi

issue() { # name subject-alt-names
  newkey "$1.key"
  openssl req -new -key "$1.key" $(digest) -subj "/CN=$1" -addext "subjectAltName=$2" \
    -addext "extendedKeyUsage=serverAuth,clientAuth" -addext "keyUsage=critical,digitalSignature" -out "$1.csr"
  openssl x509 -req -in "$1.csr" -CA ca.crt -CAkey ca.key -CAcreateserial $(digest) -days 90 \
    -copy_extensions copy -out "$1.crt" 2>/dev/null
  rm "$1.csr"
  chmod 600 "$1.key"
}

issue healer "DNS:localhost,IP:127.0.0.1,URI:spiffe://heals.dev/healer"
issue probe-k8s "URI:spiffe://heals.dev/probe/k8s"
for p in "${patients[@]}"; do issue "patient-$p" "URI:spiffe://heals.dev/patient/$p"; done

echo "$alg certificates in $(pwd):"
ls -1 *.crt
cat <<HINT

healer:        HEALS_TLS_CERT=$(pwd)/healer.crt HEALS_TLS_KEY=$(pwd)/healer.key HEALS_TLS_CA=$(pwd)/ca.crt \\
               HEALS_MULTI_PATIENT_PROBES='k8s:*' tools/dev/healer.sh
BEAM probe:    {HealProbe, ..., healer: "localhost:7443", tls: [certfile: ".../patient-<name>.crt", keyfile: ".../patient-<name>.key", cacertfile: ".../ca.crt"]}
heal-k8s:      --healer localhost:7443 --patients checkout=shop --tls-cert $(pwd)/probe-k8s.crt --tls-key $(pwd)/probe-k8s.key --tls-ca $(pwd)/ca.crt
HINT
