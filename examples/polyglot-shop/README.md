# polyglot-shop

A small shop in four languages on a local kind cluster, for breaking things
and watching heals fix them. The end-to-end demo for design partners.

```sh
tools/dev/playground.sh up                 # build, cluster, deploy, wait until every probe is linked
tools/dev/playground.sh fault gateway       # break checkout, follow the heal
tools/dev/playground.sh watch              # every incident and treatment event, live
tools/dev/playground.sh down               # delete the cluster, stop the healer
```

Needs Docker Desktop, kind, kubectl, openssl, rsync, and mise with this
repository's Erlang and Elixir (`mise install`) for the healer. The SDK
repositories must sit next to this one (`../sdk-go`, `../sdk-py`,
`../sdk-rs`) or be named with `HEALS_SDK_DIR` (or `HEALS_SDK_GO`, `_PY`,
`_RS`).

## The services

| Service | Language, probe | Remedies it registers | Fault switch | Heal |
|---|---|---|---|---|
| `checkout` | Go, `heals-dev/sdk-go` | `open_circuit` (L2, reversible) | `gateway`: the payment gateway goes down, every charge fails | `open_circuit`: charges go to the fallback queue |
| `checkout` | Go, heal-k8s | `rollback_rollout` (heal-k8s) | `bad_deploy`: a new revision that panics 3 s after start | `rollback_rollout` to the previous revision |
| `payments` | Python, `heals-dev/sdk-py` | `quarantine_message` (L2, reversible) | `poison`: a message the consumer can't decode blocks the queue | `quarantine_message`: to the dead-letter list |
| `notifications` | Rust, `heals-dev/sdk-rs` | `revert_config` (L2, reversible) | `bad_config`: a config push names a relay that doesn't exist; every send fails, the queue grows | `revert_config`: back to the last known-good config |
| `orders` | Elixir, BEAM probe (`libs/heal_probe`) | `quarantine_message` (L2, reversible), `restart_child` (L1) | `crash_loop`: a poison order; the worker crashes until its supervisor gives up | quarantine the order, restart the orders subtree |

The roadmap had notifications in TypeScript. There is no TypeScript SDK yet,
so notifications is Rust.

`orders` is patient zero's order pipeline (`patients/patient_zero`) run as
the patient `orders`: the app here depends on patient zero, loads it without
starting it, and starts the same processes under its own supervisor with the
BEAM probe over mutual TLS and a small HTTP endpoint.

Each service has background traffic, reports each failure as a signal, and
serves `GET /healthz`, `GET /status` and `POST /fault/<name>`,
`POST /fault/clear` on port 8080. `playground.sh fault` reaches them through
the Kubernetes API server's service proxy, so nothing is port-forwarded.

## How it fits together

```
 kind cluster "heals-playground"                         this machine
 ┌──────────────────────────────────────────────┐
 │ shop-checkout       checkout (Go SDK)  ──────┼──┐
 │ shop-payments       payments (Py SDK)  ──────┼──┤   mutual TLS 1.3, ML-KEM-1024
 │ shop-notifications  notifications (Rust SDK)─┼──┤   host.docker.internal:17443
 │ shop-orders         orders (BEAM probe) ─────┼──┤   ┌──────────────────────────────┐
 │ heals               heal-k8s ────────────────┼──┴──►│ healer (apps/healer, mix)    │
 └──────────────────────────────────────────────┘      │ 127.0.0.1:17443, runbooks    │
                                                        │ from healer/playground.exs   │
                                                        │ Postgres: heals_playground   │
                                                        └──────────────────────────────┘
```

- **One namespace per patient.** Whoever can create pods in a patient's
  namespace speaks for it (`probes/heal_k8s/README.md`), so the services don't
  share one. heal-k8s maps each patient to its namespace
  (`--patients checkout=shop-checkout;...`), reads cluster-wide and may only
  update Deployments, ReplicaSets and ConfigMaps in the shop's namespaces
  (`deploy/heal-k8s.yaml`).
- **The healer runs on this machine**, not in the cluster: it is the same
  `mix run` as the other dev demos, with mutual TLS and no plaintext
  listener. Docker Desktop forwards `host.docker.internal` to this machine's
  loopback, so the healer stays bound to 127.0.0.1. Its certificate is issued
  by `playground.sh` from the `tools/dev/certs.sh` CA with one extra name,
  `host.docker.internal`; every probe and SDK checks that name, the CA and
  the URI SAN `spiffe://heals.dev/healer`.
- **Certificates:** `tools/dev/certs.sh checkout payments notifications
  orders` makes one per patient (`spiffe://heals.dev/patient/<name>`) and one
  for heal-k8s (`spiffe://heals.dev/probe/k8s`); each goes into its
  namespace as Secret `heals-probe`. ConfigMap `heals-healer` carries the
  healer's address and its public signing key, which every probe pins.
- **Runbooks** (`healer/playground.exs`) replace the healer's config runbooks
  for this run. Each names its executor and senders as exact principals:
  `patient:<name>` for the service's own probe, `probe:k8s` for heal-k8s. So
  checkout's SDK can't make heal-k8s roll back the deployment, and heal-k8s's
  reports can't open checkout's circuit.
- **Autonomy:** the healer's default, `assist`. Every remedy here is level 1
  or 2, which `assist` runs without approval; the healer still checks the
  verdict, the offered remedies, budgets and flapping first, then verifies
  each treatment (10 s grace, 30 s settle) and keeps it or rolls it back.

## How the SDKs are vendored

None of the SDKs is published. `playground.sh up` copies the working trees of
the sibling repositories (without `.git`, build output or virtualenvs) into a
staging build context, `~/.cache/heals-playground/context`, laid out as:

```
context/
  app/   libs/ protocol/ patients/patient_zero/ probes/heal_k8s/ examples/polyglot-shop/
  sdk-go/  sdk-py/  sdk-rs/
```

- **Go:** `checkout/go.mod` has `replace github.com/heals-dev/sdk-go => ../../../../sdk-go`,
  which is `app/../sdk-go` both in your checkout and in the context.
- **Rust:** `notifications/Cargo.toml` has `heals = { path = "../../../../sdk-rs" }`, the same way.
- **Python:** `payments/Dockerfile` runs `pip install /src/sdk-py` from the copy.
- **Elixir:** `orders/mix.exs` uses this repository's `libs/heal_probe` and
  `patients/patient_zero` as path dependencies.

Images are tagged with their content id and loaded into kind
(`imagePullPolicy: Never`); nothing is pushed anywhere.

## Files

| Path | What |
|---|---|
| `checkout/`, `payments/`, `notifications/`, `orders/` | The services and their Dockerfiles |
| `heal-k8s/Dockerfile` | heal-k8s (`probes/heal_k8s`) as an image for the cluster |
| `deploy/namespaces.yaml`, `deploy/shop.yaml`, `deploy/heal-k8s.yaml` | Namespaces, the four Deployments and Services, heal-k8s with its RBAC |
| `healer/playground.exs` | The shop's runbooks; starts the healer and logs each probe session with its principal |
| `k8s/checkout.yaml` | The single-service setup used by `tools/dev/kind.sh` (checkout from `heals-dev/sdk-go`) |

The run recorded on 12 Dec 2026, and what each fault shows:
`heals-dev/docs`: `20-playground.md` and `17-testing.md`.
