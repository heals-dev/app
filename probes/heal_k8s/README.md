# heal-k8s

The heals probe for Kubernetes. It watches pods and deployments labelled
`heals.dev/patient=<name>`, streams their symptoms to the healer (crash loops,
OOM kills, start failures, readiness, stuck rollouts), and runs the remedies
the healer signs: `rollback_rollout`, `scale`, `restart_rollout`, `set_flag`.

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
  once per patient and namespace.
- A link to the healer opens only for a configured patient, on its first
  symptom. A link the healer refuses for identity (`not_authorized`: the
  operator's certificate doesn't cover the patient) stops for good.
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
  one verified pod is enough there. A rollout that stalls on crashing pods is
  also reported from the Deployment's own status (`ProgressDeadlineExceeded`),
  which pods can't forge.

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
bursts of 10) within the operator's global one (2 a second, bursts of 20).
Several misbehaving patients together can still use up the global lookup
budget.

`--namespace` still limits what the operator watches (empty means all). The
operator needs `get` on replicasets, deployments, statefulsets and daemonsets
in the watched namespaces, besides watching pods and deployments.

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
| `--kubeconfig`, `--namespace`, `-v` | cluster access, watch scope, debug logs |

Local demo: `tools/dev/kind.sh`, then `tools/dev/k8s-probe.sh` (it passes
`--patients checkout=shop`; override with `HEALS_PATIENTS`).
