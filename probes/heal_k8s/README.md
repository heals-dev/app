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
  targets.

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
