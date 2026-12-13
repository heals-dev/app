# heals Helm chart

The healer and heal-k8s on Kubernetes. The design, and the other install
paths, are in heals-dev/docs `24-installation.md`.

Status: a skeleton, written against the release images and `heals init`
(app branch `install`). `helm lint`, `helm template` and kubeconform pass
(`tools/check-deploy.sh`); not yet installed on a cluster from published
images.

| Part | Kind | Notes |
|---|---|---|
| healer | StatefulSet, 1 replica | uid 10001, read-only root filesystem, no capabilities, no service account token; Service with the probe link (7443), HTTP ingest (7480) and the approvals API (7490) |
| Postgres (optional) | native sidecar in the healer's pod | `database.bundled.enabled`; listens on 127.0.0.1 only; a PVC. For trials and small installs |
| heal-k8s | Deployment, 1 replica | uid 65532, distroless; watches only `healK8s.patients`' namespaces |
| RBAC | 2 ClusterRoles, RoleBindings per patient namespace | the rules of `probes/heal_k8s/deploy/rbac.yaml`, never a ClusterRoleBinding |
| Certificates (optional) | cert-manager | `certManager.enabled` |
| NetworkPolicies | one per component | deny by default; open only what values name |

Kubernetes 1.29 or later (native sidecars).

## 1. Verify the images

```sh
tag=v0.1.0
id="https://github.com/heals-dev/app/.github/workflows/release-images.yml@refs/tags/$tag"
for image in heals-healer heals-k8s; do
  cosign verify docker.io/milsiz/$image:$tag --certificate-identity "$id" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    | jq -r '.[0].critical.image."docker-manifest-digest"'
done
```

Set the two digests as `images.healer.digest` and `images.k8s.digest`. A
digest wins over the tag. To refuse unsigned images at admission, see
docs `24-installation.md` (Kyverno or the Sigstore policy-controller).

## 2. Make the configuration

The healer's certificate must name its Service:

```sh
ns=heals; svc=heals-healer          # <release>-heals-healer, or "heals-healer" for a release named heals
heals init --out heals --yes \
  --name $svc.$ns.svc --name $svc.$ns.svc.cluster.local --name localhost \
  --patient checkout --k8s --sender alertmanager:checkout --approver alice \
  --database-url 'ecto://heals:<password>@db.example.internal:5432/heals' --db-ca db-ca.pem
```

`--db-ca` is only written into `healer.env`; the chart mounts the CA from
`database.external.caSecret` and sets `HEALS_DB_CA` itself. With the bundled
Postgres leave `--database-url` out: the chart builds `DATABASE_URL` from
the password Secret.

## 3. Load the Secrets

The chart reads Secrets by name and never makes one. From `heals init`'s
folder (`ca/`, `tokens/` and `operator.env` stay on the operator's machine):

```sh
kubectl create namespace $ns
kubectl -n $ns create secret generic heals-healer-tls \
  --from-file=tls.crt=heals/healer/tls/healer.crt \
  --from-file=tls.key=heals/healer/tls/healer.key \
  --from-file=ca.crt=heals/healer/tls/ca.crt
kubectl -n $ns create secret generic heals-healer-keys \
  --from-file=healer.key.json=heals/healer/keys/healer.key.json \
  --from-file=approvers.json=heals/healer/approvers.json
kubectl -n $ns create secret generic heals-healer-env --from-env-file=heals/healer.env
kubectl -n $ns create secret generic heals-k8s-tls \
  --from-file=tls.crt=heals/probes/probe-k8s.crt \
  --from-file=tls.key=heals/probes/probe-k8s.key \
  --from-file=ca.crt=heals/probes/ca.crt
kubectl -n $ns create configmap heals-healer-pub \
  --from-file=healer.pub.json=heals/probes/healer.pub.json
# external database over TLS:
kubectl -n $ns create secret generic heals-db-ca --from-file=ca.crt=db-ca.pem
# or the bundled Postgres:
kubectl -n $ns create secret generic heals-db --from-literal=password="$(openssl rand -hex 32)"
```

`heals-healer-env` holds the intent log key and the ingest tokens. The
chart sets every path and listen address over what it holds, so
`healer.env`'s paths don't matter here.

With cert-manager (`certManager.enabled`), skip the two `tls` Secrets:
cert-manager writes them from `certManager.issuerRef`. The healer checks
probes against that issuer's CA, so probes outside the cluster need
certificates from the same CA. A cert-manager CA Issuer over `heals init`'s
CA does that, but puts the CA key in the cluster. Certificates are P-384:
`--alg mldsa87` has no cert-manager equivalent.

## 4. Install

```sh
helm install heals deploy/helm/heals -n $ns \
  --set images.healer.digest=sha256:... --set images.k8s.digest=sha256:... \
  --set-json 'healK8s.patients={"checkout":["shop"]}' \
  --set-json 'networkPolicy.ingestFrom=[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"monitoring"}}}]' \
  --set-json 'networkPolicy.databaseTo=[{"ipBlock":{"cidr":"10.20.0.5/32"}}]' \
  --set database.external.caSecret=heals-db-ca
```

Or put the same in a values file; `values.yaml` documents every value, and
`ci/*-values.yaml` are worked examples.

## 5. Check: heals doctor

```sh
kubectl -n $ns port-forward svc/heals-healer 7490:7490 &
set -a; . heals/operator.env; set +a
export HEALS_URL=https://localhost:7490
heals doctor --rpc "kubectl -n $ns exec -i heals-healer-0 -c healer -- /app/bin/healer rpc" \
  --smoke --patient checkout
```

## Notes

- **One healer.** No high availability yet; the StatefulSet keeps it to one
  pod and its volume.
- **Secrets change, pods don't.** The healer reads its files at start. After
  rotating a Secret, `kubectl rollout restart statefulset/heals-healer`, or
  set `healer.restartToken` to a value that changes with them.
- **Approvers** in `approvers.json` are imported at each start, only those
  the healer doesn't have yet: a token revoked since never comes back.
- **NetworkPolicies** do nothing without a network plugin that enforces
  them. Ingest and the approvals API admit no one until
  `networkPolicy.ingestFrom` and `approvalsFrom` name peers;
  `kubectl port-forward` still works. Narrow `networkPolicy.apiServer` to
  your API server's addresses.
- **heal-k8s** treats the right to create pods in a patient namespace as
  authority over that patient: don't list shared namespaces.
- **Cluster-scoped names.** The ClusterRoles are named after the release
  (`<release>-heals-k8s-watch`, `-remedies`): two releases of the same name
  in different namespaces would collide.
- **Uninstall:** `helm uninstall heals -n $ns` leaves the bundled Postgres'
  PVC and your Secrets; delete them yourself.
