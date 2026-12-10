#!/usr/bin/env bash
# Creates a local development CA and certificates for mTLS between probes and
# the healer, in tools/dev/certs/ (git-ignored). DEV ONLY.
#
# P-384 keys and SHA-384 signatures (CNSA 1.0 classical; NSA PP-26-4956).
#   ca.crt                      the CA that probes and healer trust
#   healer.crt/.key             server certificate for localhost and 127.0.0.1
#   patient-<name>.crt/.key     a probe for one patient (spiffe://heals.dev/patient/<name>)
#   probe-k8s.crt/.key          the Kubernetes operator (spiffe://heals.dev/probe/k8s)
#
#   tools/dev/certs.sh [patient ...]     default patients: patient_zero
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p certs && cd certs
patients=("${@:-patient_zero}")

if [ ! -f ca.key ]; then
  openssl ecparam -name secp384r1 -genkey -noout -out ca.key
  openssl req -x509 -new -key ca.key -sha384 -days 365 -subj "/CN=heals dev CA" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -out ca.crt
fi

issue() { # name subject-alt-names
  openssl ecparam -name secp384r1 -genkey -noout -out "$1.key"
  openssl req -new -key "$1.key" -sha384 -subj "/CN=$1" -addext "subjectAltName=$2" \
    -addext "extendedKeyUsage=serverAuth,clientAuth" -addext "keyUsage=critical,digitalSignature" -out "$1.csr"
  openssl x509 -req -in "$1.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -sha384 -days 90 \
    -copy_extensions copy -out "$1.crt" 2>/dev/null
  rm "$1.csr"
  chmod 600 "$1.key"
}

issue healer "DNS:localhost,IP:127.0.0.1"
issue probe-k8s "URI:spiffe://heals.dev/probe/k8s"
for p in "${patients[@]}"; do issue "patient-$p" "URI:spiffe://heals.dev/patient/$p"; done

echo "certificates in $(pwd):"
ls -1 *.crt
cat <<HINT

healer:        HEALS_TLS_CERT=$(pwd)/healer.crt HEALS_TLS_KEY=$(pwd)/healer.key HEALS_TLS_CA=$(pwd)/ca.crt \\
               HEALS_MULTI_PATIENT_PROBES='k8s:*' tools/dev/healer.sh
BEAM probe:    {HealProbe, ..., healer: "localhost:7443", tls: [certfile: ".../patient-<name>.crt", keyfile: ".../patient-<name>.key", cacertfile: ".../ca.crt"]}
heal-k8s:      --healer localhost:7443 --tls-cert $(pwd)/probe-k8s.crt --tls-key $(pwd)/probe-k8s.key --tls-ca $(pwd)/ca.crt
HINT
