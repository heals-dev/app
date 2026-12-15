# heals Helm chart

The healer and heal-k8s on Kubernetes. The design, and the other install
paths, are in heals-dev/docs `24-installation.md`.

Status: installed on kind (Kubernetes 1.34) from the published, signed
v0.1.0-rc.4 images and chart, with the bundled Postgres: heal-k8s and a
patient_zero probe linked, and every `heals doctor --rpc --smoke` line
`pass`, for patient_zero and for a heal-k8s patient (the smoke heal through
heal-k8s). `helm lint`, `helm template` and kubeconform pass
(`tools/check-deploy.sh`).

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
for image in heals-healer heals-k8s heals-patient-zero; do
  cosign verify docker.io/milsiz/$image:$tag --certificate-identity "$id" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    | jq -r '.[0].critical.image."docker-manifest-digest"'
done
```

Set the two digests as `images.healer.digest` and `images.k8s.digest`. A
digest wins over the tag. The chart is signed too:
`cosign verify --new-bundle-format=false docker.io/milsiz/heals-chart:${tag#v}`
with the same identity and issuer (the repository README, Install). To refuse unsigned images at admission, see
docs `24-installation.md` (Kyverno or the Sigstore policy-controller).

## 2. Make the configuration

`heals init` from the healer image (it carries the CLI), as your own user,
with this folder mounted at the same path. `--k8s-namespace` adds the
healer Service's in-cluster names (`heals-healer.<ns>.svc` and
`.svc.cluster.local`) to its certificate, and writes `k8s/`: the Secrets and
the ConfigMap this chart reads, by the names it expects.

```sh
ns=heals
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:$PWD" -w "$PWD" \
  docker.io/milsiz/heals-healer@sha256:... \
  heals init --out heals --yes --k8s-namespace $ns \
  --patient checkout --k8s-patient checkout:shop --sender alertmanager:checkout --approver alice
```

`--k8s-patient <patient>:<namespace>[,<namespace>...]` names heal-k8s's
patients and the namespaces it watches for each (and implies `--k8s`,
heal-k8s's certificate). `heals init`'s `Next:` lines then print steps 3
and 4 for you: the `kubectl create namespace` lines and the `helm install`
line, with these patients, the chart's `--version` and image tags of the
CLI's own release, and the database chosen.

With the bundled Postgres (the default) it makes its password; for an
external one add `--database-url 'ecto://heals:<password>@db.example.internal:5432/heals' --db-ca db-ca.pem`.
A release not named `heals` has a different Service name: give it with
`--k8s-service <release>-heals-healer`.

## 3. Load the Secrets

```sh
kubectl apply -f heals/k8s/
```

| Object | Keys | From |
|---|---|---|
| Namespace `$ns` | | |
| Secret `heals-healer-tls` (kubernetes.io/tls) | `tls.crt`, `tls.key`, `ca.crt` | `heals/healer/tls/` |
| Secret `heals-healer-keys` | `healer.key.json`, `approvers.json`, `policy.pub.json` | `heals/healer/` |
| Secret `heals-healer-env` | every variable of `healer.env` | the intent log key, ingest tokens, `DATABASE_URL` |
| ConfigMap `heals-healer-pub` | `healer.pub.json` | `heals/probes/` |
| ConfigMap `heals-healer-policy` | `policy.json`, `policy.json.sig` | `heals/healer/`, as they were when `heals init` last ran |
| Secret `heals-k8s-tls` (with `--k8s`) | `tls.crt`, `tls.key`, `ca.crt` | `heals/probes/probe-k8s.*` |
| Secret `heals-db` (bundled Postgres) | `password` | `heals/db/password` |
| Secret `heals-db-ca` (external, with `--db-ca`) | `ca.crt` | the file given |

The files are 0600 in a 0700 folder that `heals/.gitignore` keeps out of
git; `ca/`, `tokens/` and `operator.env` stay on the operator's machine.
`operator.env` holds absolute paths. Made the folder on another machine,
or moved it? Run `heals init --out heals --yes` again in its new place:
it rewrites `operator.env` for that place and changes nothing else.
The chart sets every path and listen address over what `heals-healer-env`
holds. Running `heals init` again rewrites `k8s/` (and drops a manifest that
no longer applies): apply it again, then restart the healer (Notes).

With cert-manager (`certManager.enabled`), delete the two `tls` manifests
before applying: cert-manager writes those Secrets from
`certManager.issuerRef`. The healer checks probes against that issuer's CA,
so probes outside the cluster need certificates from the same CA. A
cert-manager CA Issuer over `heals init`'s CA does that, but puts the CA key
in the cluster. Certificates are P-384: `--alg mldsa87` has no cert-manager
equivalent.

## 4. Install

Every namespace in `healK8s.patients` must exist first: the chart binds
heal-k8s's roles in each, and the install fails (`namespaces "shop" not
found`) otherwise. From the signed chart (`--version` is the release tag
without its `v`: Helm finds no release candidate without it), with the
bundled Postgres, which `heals init` made the password for. `heals init`'s
`Next:` lines print this with image tags; the digests from step 1 are
better:

```sh
kubectl create namespace shop
helm install heals oci://docker.io/milsiz/heals-chart --version ${tag#v} -n $ns \
  --set images.healer.digest=sha256:... --set images.k8s.digest=sha256:... \
  --set-json 'healK8s.patients={"checkout":["shop"]}' \
  --set healer.policy.configMap=heals-healer-policy \
  --set database.bundled.enabled=true
```

`healer.policy.configMap` mounts the healing policy (runbooks, security
signal rules, per-patient modes, the quiet period; the repository README,
Policy file) and its signature at `/etc/heals/policy.json` and `.sig`, and
the policy public key from `heals-healer-keys` (`healer.policy.pubKeySecret`)
at `/etc/heals/policy.pub.json`, and sets `HEALS_POLICY_FILE` and
`HEALS_POLICY_PUBKEY`. The healer takes the policy only signed by that key.
The key is in a Secret apart from the policy's ConfigMap, so the right to
change the ConfigMap is not enough to change the policy. Left empty (the
default), the healer runs without a policy file, on the image's
compiled-in values, whatever `heals-healer-env` says; the ConfigMap need
not exist then.

The chart has no database default: it fails to render, naming the value to
set, unless you choose one, `database.bundled.enabled=true` (what `heals
init` makes by default; its `Next:` lines say which) or
`database.external.enabled=true`. With an external database (`heals init
--database-url ... --db-ca ...`) instead, and the NetworkPolicies opened for
it and for ingest:

```sh
helm install heals oci://docker.io/milsiz/heals-chart --version ${tag#v} -n $ns \
  --set images.healer.digest=sha256:... --set images.k8s.digest=sha256:... \
  --set-json 'healK8s.patients={"checkout":["shop"]}' \
  --set-json 'networkPolicy.ingestFrom=[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"monitoring"}}}]' \
  --set-json 'networkPolicy.databaseTo=[{"ipBlock":{"cidr":"10.20.0.5/32"}}]' \
  --set database.external.enabled=true --set database.external.caSecret=heals-db-ca
```

Or put the same in a values file; `values.yaml` documents every value, and
`ci/*-values.yaml` are worked examples.

## 5. Check: heals doctor

From inside the healer's pod, with the CLI the image carries; your token
goes in on stdin, for this command only (never an argument):

```sh
kubectl -n $ns exec -i heals-healer-0 -c healer -- \
  heals doctor --token-file /dev/stdin --url https://localhost:7490 --ca /etc/heals/tls/ca.crt \
  --rpc '/app/bin/healer rpc' --smoke --patient checkout < heals/tokens/approvers/alice.token
```

Or from your machine, with the `heals` CLI installed there (`mix
escript.build` in `apps/heals_cli`; the image's CLI has no `kubectl` and
can't reach your port-forward): `kubectl -n $ns port-forward svc/heals-healer 7490:7490 7480:7480`
(doctor checks ingest on 7480 too),
then `set -a; . heals/operator.env; set +a; heals doctor --rpc "kubectl -n $ns exec -i heals-healer-0 -c healer -- /app/bin/healer rpc"`
(`operator.env` points at `https://localhost:7490`, which the certificate
names). `--smoke` runs a real no-op heal and needs a probe linked for
`--patient` that offers `smoke_noop`, the remedy that does nothing. The
heal runs on the patient's own probe if it offers it, else on heal-k8s,
which offers it for every patient it watches (`healK8s.offerSmoke`, on by
default) and links for each as `probe:k8s`; so `--smoke --patient
checkout` works as soon as heal-k8s is linked, with no probe of its own.
heal-k8s is used only for the patients the healer allows it
(`healK8s.patients`). The BEAM probe offers it with `HealProbe.Remedy.SmokeNoop` in its
remedies, and the Go, Python and Rust SDKs with their opt-in smoke helper.
A BEAM patient outside the cluster can link through
`kubectl -n $ns port-forward svc/heals-healer 7443:7443` (the certificate
names `localhost`); see the Compose README, "Link a probe".

### A patient for --smoke

The patient_zero image (`docker.io/milsiz/heals-patient-zero`, verified as
in step 1) is a small BEAM app that offers `smoke_noop`, and links to the
healer with heals init's certificate. `deploy/examples/patient-zero.yaml`
runs it in a namespace of its own; its header has the steps:

```sh
heals init --out heals --yes --patient patient_zero    # as in step 2, in the same folder: adds the patient
kubectl apply -f heals/k8s/ && kubectl -n $ns rollout restart statefulset/heals-healer
kubectl create namespace playground
kubectl -n playground create secret generic patient-zero-probe \
  --from-file=tls.crt=heals/probes/patient-patient_zero.crt \
  --from-file=tls.key=heals/probes/patient-patient_zero.key \
  --from-file=ca.crt=heals/probes/ca.crt \
  --from-file=healer.pub.json=heals/probes/healer.pub.json
helm upgrade heals oci://docker.io/milsiz/heals-chart --version ${tag#v} -n $ns --reuse-values \
  --set-json 'networkPolicy.probeLinkFrom=[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"playground"}}}]'
kubectl apply -f deploy/examples/patient-zero.yaml    # with the image digest filled in
```

Then `--smoke --patient patient_zero` in the doctor line above.

## Notes

- **One healer.** No high availability yet; the StatefulSet keeps it to one
  pod and its volume.
- **Secrets change, pods don't.** The healer reads its files at start. After
  rotating a Secret, `kubectl rollout restart statefulset/heals-healer`, or
  set `healer.restartToken` to a value that changes with them.
- **Runbooks to start from.** `heals init`'s starter policy has no
  runbooks, so heal-k8s reports and the healer treats nothing. A runbook's
  `source` is exact, or left out to match every source, `pod/<name>`
  included (a pod speaks for itself until its deployment's quorum), so
  there is no starter that covers every deployment of a patient. With
  `--k8s-patient`, `heals init` prints one runbook per patient to fill in:
  a crash of `deployment/<deployment>` reported by heal-k8s, treated with
  `rollback_rollout` (`--json`: `k8s_runbook_examples`). Add one per
  deployment to `heals/healer/policy.json`, then sign and reload it (next
  note). `rollback_rollout` returns only to a revision heal-k8s marked
  `heals.dev/known-good`, and refuses when the running revision is marked,
  so a crash of a stable revision is never rolled back
  (`probes/heal_k8s/README.md`).
- **Notifications.** Approval requests otherwise only wait in
  `heals approvals`, and a security freeze waits for someone to look: on a
  pilot, one waited two hours. Post them to chat with a `format: "chat"`
  webhook (Slack, Mattermost or Rocket.Chat incoming webhook; the
  repository's docs, 18-approvals-and-heal-modes.md, Webhooks), from a
  Secret, and let the healer reach the chat service:

  ```sh
  cat > webhooks.json <<'JSON'
  [{"id": "oncall-chat", "format": "chat", "url": "https://hooks.slack.com/services/...", "patients": ["*"]}]
  JSON
  kubectl -n $ns create secret generic heals-approval-webhooks --from-file=webhooks.json
  rm webhooks.json
  ```

  ```yaml
  healer:
    approvalWebhooks: {secret: heals-approval-webhooks}
  networkPolicy:
    healerExtraEgress:
      - to: [{ipBlock: {cidr: 0.0.0.0/0}}]   # narrow it to the chat service where you can
        ports: [{port: 443, protocol: TCP}]
  ```

  A message names the patient, the steps and the command to answer
  (`heals approve <id>`); a freeze message names the command to lift it
  (`heals lift <patient> --reason "..."`, role `lift_freeze`). Read at
  start: change `healer.restartToken` after changing the Secret.
- **The policy file** is read at start too, only signed by the policy key
  (`heals/ca/policy.key.json`, kept with the CA key, off the cluster); a
  bad or unsigned one stops the healer, and its log (`kubectl -n $ns logs
  heals-healer-0 -c healer`) names the file and the JSON path of the
  problem, or the signature check that failed. To change it, edit
  `heals/healer/policy.json`, sign it, run `heals init` again in the same
  folder (it rewrites `k8s/heals-healer-policy.yaml` from the file and its
  signature, and keeps both), apply it, wait for the kubelet to update the
  mounted files (the chart mounts them in a projected volume, never with
  `subPath`; up to about a minute), and reload, with the `policy_reload`
  role (the repository README, Reload):

  ```sh
  heals policy sign heals/healer/policy.json
  heals init --out heals --yes
  kubectl apply -f heals/k8s/heals-healer-policy.yaml
  sleep 90
  kubectl -n $ns exec -i heals-healer-0 -c healer -- \
    heals policy reload --token-file /dev/stdin --url https://localhost:7490 \
    --ca /etc/heals/tls/ca.crt < heals/tokens/approvers/admin.token
  ```

  A reload too early finds the old files and says `Unchanged`; one that is
  refused keeps the policy in force and says why. `kubectl -n $ns rollout
  restart statefulset/heals-healer` works too. A new policy key needs the
  restart.

  Or, instead of `heals init`, `kubectl -n $ns create configmap
  heals-healer-policy --from-file=policy.json=heals/healer/policy.json
  --from-file=policy.json.sig=heals/healer/policy.json.sig
  --dry-run=client -o yaml | kubectl apply -f -`. Rotating the policy key
  changes `heals-healer-keys` too: apply `heals/k8s/heals-healer-keys.yaml`
  as well. `heals doctor --rpc` shows the file's SHA-256 the healer loaded
  and the key that signed it (`policy` line); the intent log records both
  at each start (`policy_loaded`).
- **Approvers** in `approvers.json` are imported at each start, only those
  the healer doesn't have yet: a token revoked since never comes back.
- **NetworkPolicies** do nothing without a network plugin that enforces
  them. Ingest and the approvals API admit no one until
  `networkPolicy.ingestFrom` and `approvalsFrom` name peers;
  `kubectl port-forward` still works. Narrow `networkPolicy.apiServer` to
  your API server's addresses.
- **Cilium.** Cilium matches the `networkPolicy.apiServer` ipBlock only to
  the `world` entity. The API server is on the node's host network, so
  heal-k8s times out listing pods and never links; `heals doctor` says
  "probes: none linked". Set `networkPolicy.cilium=true`: the chart then
  also makes a CiliumNetworkPolicy that lets heal-k8s reach the
  `kube-apiserver` entity on `networkPolicy.apiServer.ports`. It needs
  Cilium's CRDs.
- **Ubuntu 26.04 / AppArmor 5.** AppArmor 5 makes containerd's default
  profile deny signals between processes of the same container. The bundled
  Postgres can't stop its first temporary server, or later hangs at "the
  database system is starting up" until its startup probe restarts it, in a
  loop. `sudo dmesg | grep DENIED` shows lines like
  `apparmor="DENIED" operation="signal" ... peer="cri-containerd.apparmor.d//&unconfined"`.
  Run the Postgres container unconfined by AppArmor:
  `--set database.bundled.securityContext.appArmorProfile.type=Unconfined`.
  This touches only the Postgres container. Seccomp `RuntimeDefault`, the
  dropped capabilities, the read-only root and the non-root user stay. If
  the healer container shows the same denials, set
  `healer.securityContext.appArmorProfile.type=Unconfined` as well.
  Before `database.bundled.securityContext` existed, the Postgres container
  took `healer.securityContext`. It still takes the healer's
  `appArmorProfile` when its own sets none, so that older workaround keeps
  working. Other keys of `healer.securityContext` no longer reach Postgres.
- **heal-k8s** treats the right to create pods in a patient namespace as
  authority over that patient: don't list shared namespaces.
- **Cluster-scoped names.** The ClusterRoles are named after the release
  (`<release>-heals-k8s-watch`, `-remedies`): two releases of the same name
  in different namespaces would collide.
- **Uninstall:** `helm uninstall heals -n $ns` leaves the bundled Postgres'
  PVC and your Secrets; delete them yourself.
