# polyglot-shop

A small shop in four languages on a local kind cluster, for breaking things
and watching heals fix them at the root. The end-to-end demo for design
partners.

```sh
tools/dev/playground.sh up                 # build, cluster, deploy, wait until orders flow end to end
tools/dev/playground.sh fault poison        # break payments: the cascade, the root-cause heal, the recovery
tools/dev/playground.sh watch              # every incident and treatment event, and end-to-end numbers
tools/dev/playground.sh status             # pods, probe sessions, each service, end-to-end numbers
tools/dev/playground.sh down               # delete the cluster, stop the healer
```

Needs Docker Desktop, kind, kubectl, openssl, rsync, python3, and mise with
this repository's Erlang and Elixir (`mise install`) for the healer. The SDK
repositories must sit next to this one (`../sdk-go`, `../sdk-py`,
`../sdk-rs`) or be named with `HEALS_SDK_DIR` (or `HEALS_SDK_GO`, `_PY`,
`_RS`).

## The flow

```
 loadgen ──POST /orders──► orders ──POST /checkout──► checkout ──POST /charge──► payments
 (4/s, /stats)             Elixir, patient zero       Go, sdk-go   ╲              Python, sdk-py
                           BEAM probe                               ╲─POST /notify──► notifications
                                                                                      Rust, sdk-rs
```

An order goes through patient zero's pipeline in `orders` (its queue and
worker), then to `checkout`, which charges it through `payments` (the
consumer settles charges in order; a charge waits up to 450 ms) and hands a
confirmation to `notifications` (a bounded queue, drained by a sender). Plain
HTTP between Kubernetes Services, with short timeouts and retries with
backoff:

| Hop | Timeout | Retries | A failure means |
|---|---|---|---|
| loadgen → orders | 4 s | none | the order failed (`client`) |
| orders → checkout | 2.5 s | 1 after 200 ms, on connection errors only | the order failed at checkout |
| checkout → payments | 600 ms | 2 (100, 200 ms); payments dedups by order id | the order failed at payments |
| checkout → notifications | 400 ms | 1 | the order succeeds; its confirmation is pending |

`loadgen` places 4 orders a second and serves `GET /stats`: the last 10 s
and everything since start (placed, succeeded, failed, success rate, p50 and
p95 latency, confirmations pending, failures by hop). `playground.sh` prints
it as one line.

## Two modes

Every service also works on its own, so the per-service examples and fault
switches still work alone:

- **flow**: its downstream URL is set (`orders`: `CHECKOUT_URL`;
  `checkout`: `PAYMENTS_URL`, `NOTIFICATIONS_URL`) and the downstream has
  answered `/healthz`. `TRAFFIC=off` turns off a service's own background
  load; `loadgen` drives the flow.
- **standalone**: a downstream URL that isn't set, or that hasn't answered
  yet, is simulated and succeeds at once; each service makes its own
  background traffic (orders: patient zero's, the others: one every 500 ms).
  A service checks its downstream every 2 s and switches to flow when it
  first answers; readiness waits up to 10 s for that first answer. Once in
  flow, a failing downstream is a dependency failure, never simulated away.

`GET /status` on each service says which mode each hop is in. Each listens
on `LISTEN_ADDR` (host:port), by default `127.0.0.1:8080`, so its
unauthenticated fault switches are for this machine only; the manifests set
`:8080`. Run one standalone, for example (against a dev healer, or with `HEALS_HEALER` unset
for no probe):

```sh
cd examples/polyglot-shop/payments && LISTEN_ADDR=127.0.0.1:18091 python main.py   # with the SDK installed
curl -XPOST localhost:18091/fault/poison; curl localhost:18091/status
```

## Faults, the cascade, and the root cause

| Fault | Root service | What cascades | Dependency symptoms | Heal (on the root only) |
|---|---|---|---|---|
| `poison` | payments: a poison message at the head of the queue; reported after 3 failed deliveries (about 2.5 s) | charges stall, checkout's charges time out, orders fail at payments or checkout | checkout: `payments`; orders: `checkout` | `quarantine_message` |
| `bad_config` | notifications: a config push names a relay that doesn't exist; reported after 3 s of failed sends | the confirmation queue fills; checkout can't hand confirmations over; orders still succeed (degraded, not down) | checkout: `notifications` | `revert_config` |
| `gateway` | checkout: its payment gateway client fails; reported on the first failed charge | orders fail at checkout | orders: `checkout` | `open_circuit` (charges queued for later settlement) |
| `crash_loop` | orders: a poison order; the worker crashes until its supervisor gives up | intake stops: orders fail at orders | none (nothing calls orders but loadgen, which isn't a patient) | `quarantine_message` + `restart_child` |
| `bad_deploy` | checkout: a new revision that panics 3 s after start (no surge, so the old pod goes first) | orders fail at checkout | orders: `checkout` | heal-k8s `rollback_rollout` |

A service hurt by another's fault reports a **dependency symptom**: a signal
of kind `vital`, source `dependency_degraded`, subject the dependency (the
probe protocol's signal kinds are a fixed list; a `dependency` kind of its
own would be a protocol change). No runbook matches it, and the health
contract counts only crashes and supervisors giving up, so these symptoms
never start, block or undo a treatment. They are context: their incidents
open, show in `watch` and in the Scribe's reports, stop getting signals once
the root is healed, and close on their own (after 45 s without signals in the
playground, `healer/playground.exs`) with the outcome `untreated`.

The runbook that acts is the root service's own, triggered only by that
service's own probe (exact principals: `patient:<name>`, or `probe:k8s` for
the rollback). checkout's circuit breaker is not used for a payments
failure: opening it would change a healthy service and defer every charge to
hide a fault that payments' own runbook fixes in under a second, and its
verification would be confounded by that fix. The circuit stays the remedy
for checkout's own gateway client.

Each service reports its own fault after its normal retry budget, as a real
service would (payments after three deliveries, notifications after 3 s of
failures); that is the window in which the cascade shows. The heal then
takes well under a second, and each treatment is kept after the 10 s grace
and 30 s settle window.

`fault <name>` prints, as it happens: the end-to-end line every 2 s, each
incident as it opens (which service signalled what), the root treatment's
intent log, the recovery, a table of the fault's incidents (signals, status,
treatment), and the Scribe's reports (`mix healer.learning report`): the root
incident's in full, the dependency incidents' header and treatments
(`None.`). `HEALS_PLAYGROUND_REPORTS=0` skips the reports.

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
  (`--patients checkout=shop-checkout;...`), reads and watches only those
  namespaces and may only update Deployments, ReplicaSets and ConfigMaps in the shop's namespaces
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
- **One more namespace**, `shop-loadgen`, for the load generator; it isn't a
  patient and has no probe.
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
| `loadgen/` | The load generator (Go, standard library) |
| `heal-k8s/Dockerfile` | heal-k8s (`probes/heal_k8s`) as an image for the cluster |
| `deploy/namespaces.yaml`, `deploy/shop.yaml`, `deploy/heal-k8s.yaml`, `deploy/loadgen.yaml` | Namespaces, the four Deployments and Services in flow mode, heal-k8s with its RBAC, the load generator |
| `healer/playground.exs` | The shop's runbooks (none for dependency symptoms), a 45 s quiet period; starts the healer and logs each probe session with its principal |
| `k8s/checkout.yaml` | The single-service setup used by `tools/dev/kind.sh` (checkout from `heals-dev/sdk-go`) |

The runs recorded on 12 Dec 2026, and what each fault shows:
`heals-dev/docs`: `20-playground.md` and `17-testing.md`.
