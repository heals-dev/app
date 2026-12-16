# heal-k8s

The heals probe for Kubernetes. It watches pods and deployments labelled
`heals.dev/patient=<name>`, streams their symptoms to the healer (crash loops,
OOM kills, start failures, readiness, stuck rollouts), and runs the remedies
the healer signs: `rollback_rollout`, `scale`, `restart_rollout`, `set_flag`,
`revert_configmap`, `isolate_workload`, and for security incidents `capture_evidence`,
`quarantine_pod` and `deny_egress` (below).

```sh
heal-k8s --healer healer.heals:7443 \
  --patients 'checkout=shop;payments=pay,billing' \
  --tls-cert probe-k8s.crt --tls-key probe-k8s.key --tls-ca ca.crt \
  --healer-key healer.pub.json
```

## Patients and namespaces

`--patients` (or `HEALS_PATIENTS`) is required. It maps each patient to the
namespaces it lives in: `patient=ns[,ns...]`, entries separated by `;`.

The label alone proves nothing: anyone who can create a pod in a watched
namespace can set `heals.dev/patient` to any value. So:

- A symptom counts only if its patient is configured and the object is in one
  of that patient's namespaces. Everything else is dropped, counted by reason
  (`unknown_patient`, `foreign_namespace`, `refused_by_healer`), and logged
  once per patient and namespace every 10 minutes, for at most 16 patients a
  namespace: past that, only the namespace is named, as often, and the rest
  are counted.
- A link to the healer opens only for a configured patient: at start, for
  every patient with a namespace heal-k8s watches (all of `--patients`'
  namespaces, or `--namespace`'s), so its remedies are offered when the
  incident came from HTTP ingest alone (Falco, Hubble, Kyverno) and
  heal-k8s has seen no symptom of it. Each link is still one patient's, with
  its own buffer, signal budget and refusals. A link the healer refuses for
  identity (`not_authorized`: the operator's certificate doesn't cover the
  patient) stops for good.
- A remedy looks for its target only in the patient's namespaces. A patient in
  more than one namespace must name one in the treatment's `namespace` param,
  and it must be one of the patient's.
- A symptom's source is the pod's workload only as the API confirms it: the
  ReplicaSet the pod names must exist with that UID and select the pod, and
  its controlling Deployment must exist with the UID it names and select the
  ReplicaSet's pods (likewise for StatefulSets and DaemonSets). Owner
  references and labels are written by the pod's creator, so anything the API
  doesn't confirm is reported as `pod/<name>`, a source no rollout remedy
  targets. The pod must also run its owner's template (every template
  container by name, with the same image, command and args), a pod of a
  Deployment must belong to its current ReplicaSet (same
  `deployment.kubernetes.io/revision`), and a pod of a ReplicaSet must have a
  name the ReplicaSet controller makes: the ReplicaSet's name, `-`, and five
  characters of the Kubernetes random-name alphabet. The name check is a cheap
  extra bar, not a security boundary: whoever creates a pod picks its name.
- A symptom counts for a Deployment, and can drive a Deployment remedy such
  as `rollback_rollout`, only by quorum: at least min(2, desired replicas)
  distinct verified pods of its current ReplicaSet must report it (same kind
  and subject) within 10 minutes. Until then each pod's symptom is reported as
  `pod/<name>`, for that pod only. A one-replica Deployment has one pod, so
  one verified pod is enough there. Once it counts for the Deployment, its
  subject names the version of the pods: `container/app@<pod-template-hash>`.
  So a crash of a new rollout is a new incident, with its own fingerprint,
  and the same bad version deployed again is the same problem (seen on a
  pilot: a bad deploy right after a database outage joined the outage's
  incident, already treated). A pod being deleted never counts: its
  readiness lost while it drains is no symptom, and anything else it reports
  speaks only for the pod. A rollout that stalls on crashing pods is
  also reported from the Deployment's own status (`ProgressDeadlineExceeded`),
  which pods can't forge: when it starts and again every 30 s while it
  lasts. The healer counts a stuck rollout as degraded (its built-in
  `stuck_rollout` rule), so a rollback runbook can treat a release stuck on
  a version that never runs, even while the old pods still serve.

### Who can create pods is part of the patient

These checks only keep a stray pod from speaking for a workload; they cannot
prove a pod was made by its controller. Anyone who can create pods in a
namespace can copy every field of a Deployment's pods (owner references,
labels, template, a controller-style name) and can create as many copies as a
quorum needs. **heals treats the right to create pods in a patient's
namespace as authority over that patient**: it is within the patient's trust
boundary, like the right to edit its Deployments. Grant `create` (and
`update`/`patch`) on pods in a patient's namespaces only to the principals
that already deploy that patient: its CI/CD identity, its controllers, its
owners. Don't share a patient's namespace with other tenants or workloads, and
don't map namespaces where untrusted principals create pods to a patient in
`--patients`.

What one patient's pods can cost the others is bounded: each patient has a
quorum table of its own (a full one makes room within that patient only), and
the owner lookups its pods cause have a budget of their own (1 a second,
bursts of 10) within the operator's global one, which holds every configured
patient's share at once (1 a second and bursts of 10 per patient, at least 2
a second and bursts of 20), so misbehaving patients can't use up the lookups
of the others. Each patient may also send only 20 symptoms a second, bursts of 100,
and with more than ten configured patients 200/n a second and bursts of
1000/n (at least 1), so all of them together fit the healer's budget; the
rest are dropped and counted (`rate_limited`). The healer takes the
signals of every patient of the operator's certificate from one budget (200 a
second) and refuses the excess for good, so without this one patient's pods
could crowd out the others' symptoms. The pod and owner caches keep a
fixed-size digest of each container's image, command and args, at most 32
labels (past that only the patient label), only the controller reference
(an oversized one is blanked) and at most 64 containers; a pod that the
namespace's patient mapping refuses is kept as a stub, and expired owner
answers are dropped on every insert (at most 1024 held). The number of
cached pods is bounded too: each patient has a share in each of its
namespaces, and each watched namespace one more for pods labelled with a
patient it doesn't allow, of `--max-pods` pods each (default 1000); all
shares together hold at most `--max-pods` times their number, so a full
share never takes another's room. A pod past its share is not cached and
reports no symptom: its events are dropped before the informer sees them,
the first refusal of each share is logged, and the 30-second report counts
them. A cached pod keeps its place until it is deleted; the room it leaves
goes to the next pod of that share the API lists or changes, and a relist
keeps the pods cached before. Deployments are capped the same way, at
`--max-deployments` per share (default 100), and a deployment with no
patient label on itself or its template is never cached. Pods and
deployments are listed and watched without the API's watch-list streaming,
in pages of 10 read from etcd, each page capped and slimmed before the next,
so the cap sees every relist and a list never holds more than a page of
whole objects. Every string a cached object keeps is bounded (the status
image to 512 bytes, reasons and phase to 128, a revision only as up to 20
digits).

The operator lists and watches pods and deployments only in the namespaces
`--patients` names, with one pair of informers per namespace, and caches only
the fields detection reads (no managed fields, environment, volumes or other
annotations). Pods and deployments in any other namespace are never listed,
so a tenant elsewhere in the cluster can't fill the operator's memory.
`--namespace` narrows this to one of those namespaces; a value that is none of
them is refused at start. The operator needs `get` on replicasets,
deployments, statefulsets and daemonsets in the watched namespaces, besides
watching pods and deployments. `deploy/rbac.yaml` has the roles: seeing and
acting, each bound with a RoleBinding in each patient namespace. Upgrading
from a cluster-wide binding: `kubectl apply` doesn't remove it, so run
`kubectl delete clusterrolebinding heal-k8s-watch`.

## Remedies

- **The object validated, and only it.** A remedy finds its deployment or
  ConfigMap with one `get` by name in the patient's namespace, labelled for
  the patient. Apply and the undo (up to 24 hours later) read it again by
  name and refuse it unless it has the same UID and still carries the
  patient label: one deleted and made again under that name, or relabelled,
  is left alone. The undo of `scale`, `rollback_rollout`, `set_flag` and
  `revert_configmap` also refuses when the field it set was changed again
  since (scaled again, a new deploy, the flag set again, the ConfigMap
  edited): that later change stays.
- **`revert_configmap` returns to a known-good version.** heal-k8s keeps a
  copy of each patient ConfigMap on the ConfigMap itself (annotations
  `heals.dev/known-good`, `-digest`, `-data`, gzipped, at most 192 KiB) once
  its contents stayed the same for 5 minutes while every deployment of the
  patient in that namespace ran stable (all replicas updated and Ready for 5
  minutes, as for revisions). `revert_configmap` (params `configmap`,
  `namespace`) writes that copy back, checked against its digest, and
  refuses a ConfigMap already at its known-good version: the failure has
  another cause. Pods read a ConfigMap as environment variables only at
  start and as a volume after the kubelet's sync, so the applied result says
  so; a `restart_rollout` step after it applies it now. Known good means the
  patient ran Ready with the contents in place: a change pods read only at
  start may be marked before it was tried. It needs `patch` on ConfigMaps
  (`deploy/rbac.yaml`); without it nothing is marked and the remedy refuses.
- **An unknown outcome is not answered.** A step that overruns its deadline,
  or whose Kubernetes call times out or loses its connection, may have taken
  effect or not. It is not reported as failed (the healer would record the
  treatment as rolled back while the change stayed): it gets no answer, so
  the healer ends the treatment `interrupted` and freezes the patient until a
  person looks.
- **`rollback_rollout` only after a recent rollout.** It fixes a crash loop
  after a bad deploy, so the revision the deployment runs must have been
  rolled out within `rollout_within_minutes` (default 60, at most 1440). A
  deployment that has run its revision for longer is not rolled back, whoever
  can make its pods crash: the step fails with that reason. A rollout counts
  from when its ReplicaSet was made. A template deployed before and deployed
  again takes up its old ReplicaSet (the controller adds a
  `revision-history`): that rollout counts from when it completed (the
  deployment's Progressing condition names the ReplicaSet as available) or,
  while it hasn't (a crash loop), from its oldest pod. So the same bad
  version shipped twice is rolled back twice, and a revision that completed
  long ago stays long ago, however its pods are replaced since. A deployment that is paused,
  that its controller hasn't synced yet, or whose template isn't the one its
  current ReplicaSet runs is refused too, so a change written to the spec but
  not rolled out yet is never overwritten.
- **`rollback_rollout` only to a revision known to work.** heal-k8s marks a
  deployment's current ReplicaSet `heals.dev/known-good: <time>` once the
  rollout is complete and every one of its pods has been Ready for 5
  minutes (it patches the annotation: `patch` on `replicasets`). A rollback
  returns to the newest earlier revision with that mark, skipping any that
  never ran stable, and refuses when there is none. It also refuses when the
  revision running now is marked: a revision that ran stable and crashes now
  crashes for another reason (a dependency down, load, data), and going back
  to an older one doesn't treat that. Seen on a pilot: during a Mongo outage
  the pods of a stable revision crash-looped within an hour of a rollout, and
  the rollback went back to the revision before, which had itself been
  rolled away from as broken. A revision deployed before heal-k8s ran is
  marked once heal-k8s sees it running stable; one older than that is never
  a target until it runs again.
- **`heals.dev/no-rollback: "true"`** on a deployment, or on its pod template
  (which marks that revision only), refuses `rollback_rollout`. Mark a
  security fix this way: a crash that a client can provoke in the new
  revision must not bring back the vulnerable one without a person.
- **A rollback keeps the pods isolable.** `rollback_rollout`, and its undo,
  refuse a template that lacks the `heals.dev/patient` label the current
  pods carry, or that uses the host network when the current pods don't, so
  a rollback can't take an isolated deployment's pods out of its
  `heals-isolate-<id>` policy. Both also refuse a deployment that a
  heal-k8s isolation policy isolates now: undo the isolation first.

## Isolation

`isolate_workload` (level 3, reversible) cuts a deployment's or a pod's
traffic with a NetworkPolicy in its namespace, and leaves it running for
inspection. In `assist` mode it waits for approval.

```json
{"workload": "deployment/checkout",
 "dns": true,
 "allow_ingress": [{"namespace": "monitoring", "pods": {"app": "prometheus"}, "ports": [{"port": 9090}]}],
 "allow_egress":  [{"cidr": "10.1.0.0/16", "ports": [{"port": 5432, "protocol": "TCP"}]}]}
```

- **What it selects.** For `deployment/<name>`: the deployment's selector plus
  `heals.dev/patient=<patient>`; its pod template must carry that label. For
  `pod/<name>`: the pod gets `heals.dev/isolation=<id>` and the policy
  selects that and the patient label. Host-network pods are refused: a
  NetworkPolicy doesn't apply to them. A deployment's isolation is also
  refused while any of its pods that hasn't finished (listed with the
  deployment's own selector, older revisions of an unfinished rollout
  included) uses the host network or lacks `heals.dev/patient=<patient>`:
  the policy couldn't reach that pod, so the workload would be reported
  isolated while it isn't.
- **What stays open.** Nothing, except DNS to kube-dns in kube-system (unless
  `dns: false`), each `--isolation-keep-egress` entry (such as the healer's
  address, so the patient's own probe keeps reporting), and the params' allow
  rules: at most 8 a direction, each one peer (`cidr`, or `namespace` and/or
  `pods`) and at most 8 ports. A CIDR wider than /8 (IPv4) or /16 (IPv6), an
  empty pod selector, a rule without a peer and unknown fields are refused,
  and so is an IPv4-mapped IPv6 CIDR (`::ffff:0:0/96`; give the IPv4 form).
- **New connections only.** Kubernetes leaves it to the network plugin
  whether a new NetworkPolicy ends connections established before it, and
  many let tracked flows go on: a reverse shell opened before the isolation
  may stay open. heal-k8s neither ends nor checks those connections, so an
  applied isolation's result detail says so. Restart or delete the pods to end
  them. If your network plugin does end established connections when a
  policy starts to deny them (check it on your cluster: open a connection,
  isolate, see that it drops), run with `--networkpolicy-ends-established`
  and the detail says both new and established connections are cut.
- **Other policies add up.** Kubernetes NetworkPolicies are additive: traffic
  that any policy selecting a pod allows stays allowed, whatever another
  denies. So before it makes its policy (in validation, and again just
  before the create) heal-k8s lists the namespace's NetworkPolicies (at most
  500; more is refused) and refuses the isolation, naming them, if any of
  them selects the target's pods (for a deployment, its pod template's
  labels and those of every pod its selector matches, at most 500; more is
  refused) and
  has an allow rule. Remove or narrow those policies first. A policy that
  only denies is no obstacle, but a direction it closes stays closed: the
  isolation then adds no allow rule there (no DNS, kept egress or params
  rule), since that would add up with it and open what was closed. heal-k8s can't see what lies
  outside the NetworkPolicy API (a network plugin's own or cluster-wide
  policies, such as Calico's GlobalNetworkPolicy or Cilium's), nor a policy
  made after the isolation: either can open an isolated workload again.
- **Its own, and only its own.** The policy is named `heals-isolate-<id>`,
  labelled `app.kubernetes.io/managed-by=heal-k8s` and the patient, annotated
  with the workload and the id, and owned by the workload (it goes when the
  workload goes). A workload already isolated is refused. The undo deletes
  the policy only if its UID and id are the ones it made (and with a UID and
  resourceVersion precondition), then takes the pod's label off if it is still
  the isolation's. It never changes or deletes another policy. An isolation
  that fails halfway (the pod can't be labelled, the create's answer is lost)
  deletes its policy with a context of its own, bounded to 10 seconds, so it
  is cleaned up even when the step's own deadline ended it; a policy that
  can't be deleted is named in the step's error.
- **Enforcement.** A NetworkPolicy does nothing without a network plugin that
  enforces it (Calico, Cilium, kind's kindnet: checked on kind 0.30), and the API
  accepts one either way. heal-k8s can't tell, so every isolation is refused
  until it runs with `--networkpolicy-enforced`.
- **Enforced before applied.** The plugin enforces a policy some time after
  the API stores it, on a pod labelled for it only once it has taken the
  label in: Cilium gives the pod a new identity, which took 19 s on an idle
  k3s and over 30 s on a busy one, and the pod's traffic flows on until then.
  With `--networkpolicy-check=cilium` an isolation waits until each pod it
  selects has a ready CiliumEndpoint whose identity carries the labels the
  policy selects, and is reported applied only then; one not enforced within
  `--networkpolicy-check-timeout` (90 s) is undone and the step fails. It
  needs `get` on `ciliumendpoints` (cilium.io) in the patient namespaces.
  The step's deadline grows with the wait, and the healer gives containment
  steps `containment_step_timeout_ms` (180 s). Without the flag, applied
  means the policy and label are made.

## Security response

The healer treats an incident from a security source (`docs/23`) with
approval only, and first captures evidence, then contains. heal-k8s offers
the three remedies that needs. Each acts only on a pod or deployment
labelled for the treatment's patient in one of its namespaces, read again
by name and refused unless it has the same UID and label, like the others.

- **`capture_evidence`** (level 0, read-only; its undo does nothing). Params
  `workload` (`pod/<name>` or `deployment/<name>`), `namespace`. For the pod,
  or a deployment's first 3 pods by name (the rest counted): its spec (8 KiB
  of JSON), labels, node, phase and service account; every container's image
  and image digest (`imageID`; init and ephemeral containers too, so a
  `kubectl debug` shell shows), at most 16; and the NetworkPolicies of the
  namespace that select it (8, each spec cut to 1 KiB, the rest counted).
  Container logs are left out unless heal-k8s runs with `--evidence-logs`
  (the evidence says which, `logs_captured`): logs can hold secrets, and
  the healer keeps evidence for good, in `treatment_evidence` and in the
  incident report. With it, the last 50 lines (at most 4 KiB) of the log
  of up to 4 containers are captured, and obvious secrets in them are
  replaced with `[REDACTED]`: `Authorization` values, bearer and basic
  credentials, the values of keys like `password=`, `token=`, `secret=`,
  `api_key=` (also as `key: value` and in JSON), and PEM blocks. Redaction
  is best-effort: a secret in any other shape (a bare value, a connection
  string, a PEM block whose BEGIN line is older than the last 50 lines)
  stays. Turn it on only where a person with access to incident reports
  may read what the containers log. Every string is valid UTF-8, cut on a
  character boundary; the whole is at most 96 KiB of JSON, and pods past
  that are left out and counted. A log or list it can't read is recorded
  with its error; it fails only when the target can't be read. The
  evidence goes to the healer in the result (`TreatmentResult.evidence`)
  and is never logged or kept here. The healer puts this step first in
  every security treatment.
- **`quarantine_pod`** (level 3, forward-only). Params `workload`
  (`pod/<name>`), `namespace`. Takes a pod out of its Services and its
  ReplicaSet while it keeps running for forensics: one JSON patch removes
  the labels that the ReplicaSet's selector and every Service selecting the
  pod select it by, adds `heals.dev/quarantined=<id>`, and records the
  labels taken off, as JSON, in the annotation
  `heals.dev/quarantined-labels`; it applies only to that pod (UID), still
  labelled for the patient, with those label values. The Services drop it,
  and the ReplicaSet lets it go and starts a replacement. The patient label
  and every `heals.dev/` label stay. Refused: a pod being deleted or
  quarantined already; one controlled by anything but a ReplicaSet (a
  StatefulSet would make a pod of the same name, a DaemonSet or Job none),
  or by a ReplicaSet that selects by match expressions; one nothing selects;
  one selected by the patient label or a `heals.dev/` label; and a change
  of labels that would take the pod out of a NetworkPolicy's hold (a
  direction some policy governs now and none would after) or bring it under
  a policy it isn't under now, since either could open it. Isolate the pod
  itself first (`isolate_workload` or `deny_egress` with `pod/<name>`: they
  select it by labels that stay). It is forward-only on purpose: putting
  the labels back would return a pod that may be compromised to its Service,
  and the ReplicaSet would adopt it and delete a surplus pod, perhaps the
  one kept for forensics. The undo is written down instead, on the pod in
  the same write and in the result's detail; the healer never runs it. To
  return the pod, a person puts the labels back and removes
  `heals.dev/quarantined`.
- **`deny_egress`** (level 3, reversible). `isolate_workload` for egress
  alone: a NetworkPolicy named `heals-deny-egress-<id>` whose only policy
  type is Egress, so the workload's ingress is left as it is. DNS is kept
  only with `dns: true` (resolving names is itself a way out); every
  `--isolation-keep-egress` entry and the params' `allow_egress` rules
  stay open; `allow_ingress` is refused. Another policy that allows the
  workload's egress is named and refused (one that allows only its ingress
  doesn't matter), and a workload already isolated or denied egress is
  refused, either way round. Everything else is `isolate_workload`'s: what
  it selects, its own policy only, its undo, `--networkpolicy-enforced`, and
  new connections only. It is a plain Kubernetes NetworkPolicy, so it works
  without Cilium, and Cilium enforces it too (a CiliumNetworkPolicy, with
  egress to named domains, is not offered).

RBAC (`deploy/rbac.yaml`): these need `pods` get and patch, `services`
list and `networkpolicies` list, get, create and delete in the patient
namespaces, and `replicasets` get (in `heal-k8s-watch`). `pods/log` get is
needed only with `--evidence-logs`, and the manifest leaves it commented
out: reading logs is reading whatever the patient's containers write,
secrets included. Without it, `--evidence-logs` records each log's error
and captures the rest.

## Flags

| Flag | Meaning |
|---|---|
| `--healer` | healer address, `host:port` |
| `--patients` | patients and their namespaces (required) |
| `--tls-cert`, `--tls-key`, `--tls-ca` | mutual TLS, all three or none (plaintext only to a loopback healer) |
| `--tls-server-name` | the name in the healer's certificate, when `--healer` is an IP |
| `--healer-id` | the identity the healer's certificate must carry as a URI SAN (default `spiffe://heals.dev/healer`) |
| `--healer-key` | healer public keys to pin; without one, no treatment runs |
| `--kill-switch` | refuse every treatment; signals still flow |
| `--networkpolicy-enforced` | the network plugin enforces NetworkPolicy; without it `isolate_workload` and `deny_egress` refuse |
| `--networkpolicy-check` | `cilium`: report an isolation applied only once each pod's CiliumEndpoint shows it enforced (needs `ciliumendpoints` get); without it, applied means the policy is made |
| `--networkpolicy-check-timeout` | how long an isolation waits for that (default 90s, at most 2m); one not enforced by then is undone and fails |
| `--networkpolicy-ends-established` | the network plugin also ends connections established before a new policy; without it an applied isolation says they may survive |
| `--evidence-logs` | `capture_evidence` also captures the last log lines of containers, redacted best-effort (off: logs can hold secrets; needs `pods/log` get) |
| `--offer-smoke` | offer `smoke_noop` (level 0, reversible, no params, changes nothing; the chart's `healK8s.offerSmoke`, on by default): `heals doctor --rpc --smoke --patient <patient>` heals a watched patient with it, end to end. Only the healer's own smoke signal leads to it |
| `--isolation-keep-egress` | egress every isolation keeps, `cidr:port[/protocol],...` |
| `--max-pods` | pods cached per patient and namespace, and per namespace for unconfigured patients (default 1000); more are not watched |
| `--max-deployments` | deployments cached per patient and namespace, and per namespace for unconfigured patients (default 100); more are not watched |
| `--kubeconfig`, `--namespace`, `-v` | cluster access, one patient namespace to watch (default all of `--patients`' namespaces), debug logs |

Local demo: `tools/dev/kind.sh`, then `tools/dev/k8s-probe.sh` (it passes
`--patients checkout=shop`; override with `HEALS_PATIENTS`).
