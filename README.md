# heals

An open source, self-hosted **immune system for software and infrastructure**.
heals notices when a system drifts from a known-good, secure state (faults,
security exposures, config or infra drift), works out why, fixes it within
policy, and proves it. It starts with cheap, deterministic fixes and escalates
to AI agents only when those run out. Agents propose; a deterministic executor
acts. Built on Elixir/OTP, designed to run air-gapped.

**Status: Phase 1 complete.** The BEAM probe, the Kubernetes probe, Alertmanager and OpenTelemetry feed the healer, which opens incidents and can ask a BEAM probe read-only questions. Phase 2 (acting) is next. Design docs live in [heals-dev/docs](https://github.com/heals-dev/docs) and the website in [heals-dev/homepage](https://github.com/heals-dev/homepage); locally they sit next to this repo (`../docs`, `../homepage`).

## Repository

| Path | What it is |
|------|------------|
| `libs/heal_core` | Shared types: signals, the remedy behaviour, treatments, verdicts. No runtime deps. |
| `libs/heal_probe` | The thin probe a patient embeds. Phase 0: the remedy allow-list and local remedy runs. |
| `libs/heal_protocol` | The probe protocol for Elixir: generated messages, conversions, Ed25519 signing, admission checks. |
| `protocol/` | The language-neutral probe protocol: `.proto` schema, generated Go code, shared conformance vectors. |
| `patients/patient_zero` | Playground patient with fault switches (crash loop, slow dependency, mailbox leak). Its probe streams signals to a local healer in dev. |
| `probes/heal_k8s` | Kubernetes probe, in Go: pods and deployments labelled `heals.dev/patient` become signals, only in the namespaces `--patients` gives each patient. |
| `apps/heals_cli` | `heals`, the operator's CLI for approvals, `heals init` and `heals doctor` (see Install) (an escript on OTP only: `mix escript.build`). It shows characters that print as nothing (format, bidi and zero-width characters, odd spaces) as `<U+XXXX>`, a run of spaces as `<N spaces>`, and prints a peer's free text quoted and cut short (64 characters, reasons and advice 160). `heals approve` refuses when anything the approval binds (patient, executor, steps) would be shown cut short, unless `--full` shows it uncut (with `--steps-hash`, `--full` says it was seen in full). |
| `tools/` | `ci.sh` (the CI checks, locally) and `dev/` scripts. |

`apps/healer` is the healer: it receives probe streams over gRPC and turns signals into incidents in Postgres. Dependencies only point
one way: patients → `heal_probe` → `heal_core`; the healer never ships inside a patient.

The polyglot playground (a shop in four languages on kind or k3s, healed live by this repository's healer) and the recipes built on it live in [heals-dev/cookbooks](https://github.com/heals-dev/cookbooks), checked out next to this repository.

## Install

### Images

Three images, built from this repository's root:

| Image | Dockerfile | What it is |
|-------|------------|------------|
| `docker.io/milsiz/heals-healer` (or `ghcr.io/heals-dev/healer`) | `deploy/healer/Dockerfile` | The healer as an Elixir release on Debian 13 slim (Erlang/OTP 28.5.0.10, OpenSSL 3.5), user 10001, and the `heals` CLI (`heals init`, `heals doctor`). The entrypoint migrates the database, then starts the healer; its `HEALTHCHECK` is the release itself (`bin/healer rpc 'Healer.Release.health()'`: the supervisor is up and the database answers). Ports 7443 (probe link), 7480 (HTTP ingest), 7490 (approvals API). |
| `docker.io/milsiz/heals-k8s` (or `ghcr.io/heals-dev/heal-k8s`) | `deploy/heal-k8s/Dockerfile` | heal-k8s, a static Go binary on distroless (`static-debian13:nonroot`), user 65532. |
| `docker.io/milsiz/heals-patient-zero` (or `ghcr.io/heals-dev/patient-zero`) | `deploy/patient-zero/Dockerfile` | patient_zero, the playground patient, as a release on Debian 13 slim, user 10001, Erlang distribution off. It links to a healer from `HEALS_HEALER`, `HEALS_PATIENT`, `HEALS_TLS_CERT`/`KEY`/`CA` and `HEALS_HEALER_KEYS`, and offers `smoke_noop`: a patient for `heals doctor --smoke` anywhere. |

Base images are pinned by digest. The healer image holds no compilers and
no Erlang cookie: distributed Erlang listens on 127.0.0.1 only, and each
container makes its own random cookie in a 0400 file
(`$RELEASE_TMP/config/erlang/.erlang.cookie`, or from `RELEASE_COOKIE` or
the file `HEALS_COOKIE_FILE` names, for a mounted secret). No node is ever
given the cookie as an argument, so `ps` doesn't show it, and only a
process inside the container (`docker exec <c> /app/bin/healer remote`)
can reach the node.

Build them locally, tagged with `git describe`:

```sh
tools/release/build-images.sh                                   # docker.io/milsiz/heals-{healer,k8s,patient-zero}:<version>
HEALS_IMAGE_NAMESPACES="docker.io/milsiz ghcr.io/heals-dev" tools/release/build-images.sh
```

Release tags (`v*`) are built, signed and published by
`.github/workflows/release-images.yml` (it runs only once enabled on the
repository), to the registry namespaces in the repository variable
`HEALS_IMAGE_NAMESPACES` (default `docker.io/$HEALS_DOCKERHUB_ORG`,
`milsiz`; add `ghcr.io/heals-dev` for GHCR too). Docker Hub allows one level
under a namespace, so the images there are `heals-healer`, `heals-k8s` and
`heals-patient-zero`; on GHCR `healer`, `heal-k8s` and `patient-zero`. Docker Hub needs the secrets
`DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN`, which only the registry login
sees; GHCR uses the workflow's own token.

**An image gets a version tag only once it is signed and verified.** For
each image, in each registry, the workflow:

1. builds it and pushes it **by digest only**, with no tag;
2. signs the digest keyless (the workflow's GitHub OIDC identity, a Fulcio
   certificate, recorded in Rekor) and attaches two signed attestations:
   its SPDX SBOM (syft) and the build's SLSA v1 provenance (BuildKit's,
   signed with cosign);
3. verifies, in the same job and against that digest, the signature and
   both attestations, each for exactly this workflow on this tag
   (`--certificate-identity`) and GitHub's OIDC issuer;
4. only then tags that same digest, without a rebuild, with the version,
   and `latest` for a release that isn't a prerelease.

Any failure stops the job before step 4, so no version tag ever points at
an unsigned or unverified image. Verify one yourself before you run it (the
same for `ghcr.io/heals-dev/healer`, and for `heals-k8s` and `heals-patient-zero`):

```sh
tag=v0.2.0
id="https://github.com/heals-dev/app/.github/workflows/release-images.yml@refs/tags/$tag"
issuer=https://token.actions.githubusercontent.com
cosign verify docker.io/milsiz/heals-healer:$tag \
  --certificate-identity "$id" --certificate-oidc-issuer "$issuer"
cosign verify-attestation --type spdxjson docker.io/milsiz/heals-healer:$tag \
  --certificate-identity "$id" --certificate-oidc-issuer "$issuer"
cosign verify-attestation --type slsaprovenance1 docker.io/milsiz/heals-healer:$tag \
  --certificate-identity "$id" --certificate-oidc-issuer "$issuer"
```

The Helm chart goes through the same gate, as an OCI artifact
(`tools/release/push-chart.sh`): pushed by digest to `<ns>/heals-chart`,
signed keyless, verified, and only then tagged with the chart version (the
release tag without its `v`). The chart's signature uses cosign's classic
format (a `sha256-<digest>.sig` tag next to it), because Docker Hub doesn't
serve OCI referrers for a Helm chart; hence `--new-bundle-format=false`:

```sh
cosign verify --new-bundle-format=false docker.io/milsiz/heals-chart:0.2.0 \
  --certificate-identity "$id" --certificate-oidc-issuer "$issuer"
helm install heals oci://docker.io/milsiz/heals-chart --version 0.2.0 -n heals ...
```

To accept any release rather than one tag, use
`--certificate-identity-regexp '^https://github\.com/heals-dev/app/\.github/workflows/release-images\.yml@refs/tags/v'`.
Then run the image by the digest `cosign verify` printed
(`docker.io/milsiz/heals-healer@sha256:...`), not by tag.

Air-gapped: each release attaches one bundle per architecture to its
GitHub release, `heals-<tag>-airgap-<arch>.tar` (amd64, arm64), with the
images as OCI layouts, their SBOMs and provenance, the chart and the
Compose files. The release workflow builds it only from images and a chart
that verify, signs it keyless with the same identity, and verifies that
signature before attaching it. Verify it on the connected side, then load
it into your registry (`deploy/airgap/README.md`,
`tools/release/airgap-bundle.sh`):

```sh
cosign verify-blob heals-$tag-airgap-amd64.tar --bundle heals-$tag-airgap-amd64.tar.sigstore.json \
  --certificate-identity "$id" --certificate-oidc-issuer "$issuer"
```

To sign your own registry's copy with your key instead:
`tools/release/sign-and-sbom.sh` writes an SPDX SBOM (syft) to `dist/sbom/`,
signs the image's digest and attests the SBOM with `COSIGN_KEY`, records
nothing in public logs unless `HEALS_TLOG=1`, and verifies both with the
public key:

```sh
cosign generate-key-pair
COSIGN_KEY=cosign.key tools/release/sign-and-sbom.sh registry.internal/heals-healer@sha256:...
cosign verify --key cosign.pub --insecure-ignore-tlog=true registry.internal/heals-healer@sha256:...
```

### `heals init`

`heals init` writes everything a healer needs to start, in one folder
(default `./heals`, every folder 0700, every secret 0600, and a `.gitignore`
that keeps the folder out of git). The healer image carries the CLI, so
nothing else needs installing: run it as your own user, with the current
folder mounted at the same path, so the files are yours and the paths it
writes are right on the host:

```sh
heals() { docker run --rm -i --network host --user "$(id -u):$(id -g)" -v "$PWD:$PWD" -w "$PWD" \
  -e HEALS_URL -e HEALS_CA -e HEALS_TOKEN_FILE docker.io/milsiz/heals-healer@sha256:... heals "$@"; }
heals init --plan --json --name healer.example.com --patient checkout --k8s \
  --sender alertmanager:checkout --approver alice
heals init --yes --name healer.example.com --name 10.0.0.5 --patient checkout --k8s \
  --sender alertmanager:checkout --sender otel --approver 'alice:*=approve,*=deny,*=kill_switch'
```

Without `--user`, the image runs as its own user (10001), which can't
write your folder: `heals init` then stops before it writes anything and
says so in one line. (Or build it: `mix escript.build` in `apps/heals_cli`; it needs only
Erlang/OTP and `openssl`.) Without `--yes`, on a terminal, it asks for what
the flags left out and shows the plan before writing; `--plan` only prints
the plan (`--plan --json` for agents and review) and writes nothing.
Its `Next:` lines say how to start the healer: with `--k8s-namespace`, the
`helm install` of the chart at the CLI's own version (`--version`, so a
release candidate resolves), images by that tag (pin digests instead:
`deploy/helm/heals/README.md` step 1), and heal-k8s's patients from
`--k8s-patient <patient>:<namespace>[,<namespace>...]`, after a `kubectl
create namespace` for each of their namespaces; otherwise the `docker
compose` line to run in the Compose folder. The starter policy has no
runbooks, so a fresh healer treats nothing. A runbook's `source` is exact
(left out, it matches every source, `pod/<name>` included), so no starter
covers every deployment of a patient. For each `--k8s-patient`, `heals
init` prints a runbook to fill in with a deployment name: a crash reported
by heal-k8s, treated with `rollback_rollout` to the last revision heal-k8s
marked known-good (`--json`: `k8s_runbook_examples`).

| Path | Mode | What it is |
|------|------|------------|
| `ca/ca.crt`, `ca/ca.key` | 0644, 0600 | The CA. Its key stays here: nothing else needs it but a later `heals init`. |
| `healer/` | 0700 | What the healer reads at `--config-dir` (default `/etc/heals`): `tls/healer.crt` and `.key` (the `--name`s as DNS and IP names, the `--operator-url` host, default `localhost`, and with `--k8s-namespace` the Service's `heals-healer.<ns>.svc` names; and `spiffe://heals.dev/healer`), `tls/ca.crt`, `keys/healer.key.json` (the ML-DSA-87 step-signing key), `approvers.json`, `policy.json`, its signature `policy.json.sig` and the policy public key `policy.pub.json`. |
| `healer/approvers.json` | 0600 | The approvers and their personal tokens as the healer stores them: PBKDF2-HMAC-SHA-384 (210,000 iterations, a 16-byte salt), never the token. The image imports the approvers it doesn't have yet at each start (`HEALS_APPROVERS_FILE`); one that exists is left as it is, so a token revoked since never comes back. |
| `healer/policy.json` | 0644 | The healing policy (the Policy file paragraph, under Getting started): runbooks, security signal rules, per-patient modes and the quiet period, read at start (`HEALS_POLICY_FILE`). Written once, valid and empty (`{"runbooks": [], "security_signals": [], "modes": {}}`: none of the image's sample runbooks), and never again: it is yours to edit, and to sign (`heals policy sign`). |
| `healer/policy.json.sig`, `healer/policy.pub.json` | 0644 | The policy's signature (made for the starter only; after an edit, `heals policy sign` makes it) and the policy public key the healer pins (`HEALS_POLICY_PUBKEY`). |
| `ca/policy.key.json` | 0600 | The operator's policy key (ML-DSA-87): it signs `healer/policy.json`. Made once, kept with the CA key, never given to the healer. |
| `probes/` | 0700 | A certificate and key per `--patient` (`spiffe://heals.dev/patient/<name>`), heal-k8s's with `--k8s` (`spiffe://heals.dev/probe/k8s`), `ca.crt`, and `healer.pub.json`, the public key probes pin. |
| `keys/intent_log.key` | 0600 | The intent log's chain key (32 random bytes). |
| `db/password` | 0600 | With the bundled Postgres (the default, `--bundled-db`): its random password, also in `DATABASE_URL` (`127.0.0.1:5432`, database and user `heals`). `--database-url` (and `--db-ca`) name an external one instead. |
| `tokens/ingest/<sender>.token` | 0600 | An HTTP ingest token per `--sender name[:patients]` (without any, one named `default`, for any patient: ingest off loopback needs a token); `heals init` prints the principal (`ingest:<12 hex>`) runbooks name it by. |
| `tokens/approvers/<id>.token` | 0600 | A personal token per `--approver id[:scope=role,...]` (roles `approve`, `deny`, `lift_freeze`, `kill_switch` and `policy_reload`, the last two for scope `*` only; default `admin` with every role). |
| `healer.env` | 0600 | The healer's environment, for `docker run --env-file`, Compose's `env_file` or a systemd `EnvironmentFile`: TLS on every listener (on `--listen`, default `0.0.0.0`), the signing key, the intent log key, the ingest tokens, heal-k8s as a multi-patient probe, the approvers file, the policy file and its public key, and `DATABASE_URL` (and `HEALS_DB_CA`). |
| `k8s/` | 0600 | With `--k8s-namespace <ns>`: the Namespace, Secrets and ConfigMap the Helm chart reads, by its names (`heals-healer-tls`, `heals-healer-keys`, `heals-healer-env`, `heals-healer-pub`, `heals-healer-policy`, `heals-k8s-tls`, `heals-db` or `heals-db-ca`): `kubectl apply -f heals/k8s/`. `heals-healer-policy` holds `healer/policy.json` and its `.sig` as they were when `heals init` last ran; `heals-healer-keys` holds `policy.pub.json`. |
| `operator.env` | 0644 | `HEALS_URL` (`--operator-url`, default `https://localhost:7490`: Compose and the chart publish the approvals API to no one else), `HEALS_CA` and `HEALS_TOKEN_FILE` for the `heals` CLI on this machine. Its paths are absolute. Moved or copied the folder (made on a server, used on a laptop)? Run `heals init --out <folder> --yes` in its new place: it writes them anew and changes nothing else. |
| `heals-init.json` | 0600 | What was asked for: run `heals init` again in the folder to add patients, senders and approvers. Files that exist are kept; `healer.env`, `operator.env`, `approvers.json`, `k8s/` and the CA copies are made again and written only if they changed. One that would stay the same keeps its bytes, inode and mtime, so a running container that bind-mounts it (Docker Desktop) keeps seeing it. An approver in `approvers.json` keeps its salt and hash while they still hold for its token, name and roles. |

Certificates are P-384/SHA-384 by default, or ML-DSA-87 (`--alg mldsa87`,
OpenSSL 3.5 or later), made with `openssl` as `tools/dev/certs.sh` makes
them; leaves last `--days` (365), the CA `--ca-days` (3650). The healer
reads its files at start: after rotating a certificate (remove
`healer/tls/healer.*` and run `heals init` again), restart it (the chart:
`healer.restartToken`).

Then run it: `deploy/compose` (one host: the healer and its Postgres, the
files given as Compose secrets, no `chown`) or `deploy/helm/heals`
(Kubernetes), each with a README. The healer runs with a read-only root
filesystem; it writes only under `RELEASE_TMP` (`/run/heals`) and `/tmp`.
The database must be reachable from the healer: over TLS with `HEALS_DB_CA`
for any host that isn't loopback (the healer refuses plaintext to another
host).

### `heals doctor`

`heals doctor` checks a running healer and prints a `pass`, `warn`, `fail`
or `skip` line per check; any `fail` exits non-zero (`--json` for agents).

```sh
set -a; . heals/operator.env; set +a          # moved the folder? run heals init in it again first
heals doctor                                   # through the approvals API only
heals doctor --rpc 'docker exec heals-healer-1 /app/bin/healer rpc' --smoke
```

`--rpc 'docker exec ...'` needs the CLI on the host (the image has no
`docker`): with only the image, run doctor inside the healer's container,
as `deploy/compose/README.md` and `deploy/helm/heals/README.md` show.

| Check | How |
|-------|-----|
| approvals API, ingest | `/healthz` answers (`--ingest-url`, default the API's host on 7480) |
| certificate | TLS 1.3 to the API: the chain verifies against `HEALS_CA`, the host name matches, the certificate names `spiffe://heals.dev/healer`; its expiry (a warning within 30 days) |
| token, database | `/v1/whoami` signs in, which also shows the database answers (the healer reads the token's credential from it) |
| kill switch | from `/v1/whoami`; on is a warning |
| intent log, signing key, probes, listeners, database | with `--rpc` only: the healer itself (`Healer.Release.doctor/0`) verifies the intent log's chain and prints its head (keep it elsewhere, `HEALS_INTENT_LOG_ANCHOR`), says whether the signing key is loaded, lists the linked probes, and each listener's address and TLS (plaintext off loopback fails) |
| policy | with `--rpc` only: the policy file the healer loaded at start, the first 12 hex digits of its SHA-256 (the intent log's `policy_loaded` entry holds it whole), the first 16 of the policy key that signed it, and what it sets, such as `pass  policy        /etc/heals/policy.json sha256:5f1c0e9a2b7d signed by 6ce85ebd8d9d5a31: 3 runbooks, 2 security rules, 1 mode; compiled-in quiet period`; `skip` without a policy file |
| smoke | with `--rpc --smoke`: a real heal of `--patient` (default `patient_zero`) that changes nothing, each stage timed: the healer's own smoke signal (source `heals/smoke`, principal `operator:smoke`, which no probe or ingest token can send), an incident, the built-in `heals/smoke` runbook, one signed `smoke_noop` step applied by a linked probe that offers it, verified through the settle window, kept (`Healer.Release.smoke_heal/3`, `Healer.Healing.Smoke`). That is the patient's own probe if it offers `HealProbe.Remedy.SmokeNoop` (opt-in on its allow-list; patient_zero does), else a multi-patient probe the healer allows for the patient that offers it (heal-k8s, `--offer-smoke`); the pre-check and the runbook pick it by the same rule. At most one per patient every 10 minutes (`:healing`, `smoke_interval_ms`): another within that time is a `skip` that says when the last ran; it counts toward the patient's treatment budget; `smoke_started` and `smoke_finished` go to the intent log |

The approvals API exposes no intent log, probe list or signing key state,
so doctor doesn't invent an endpoint for them: it uses the release's own
`rpc`, which reaches the node only from inside its container or host
(distributed Erlang on 127.0.0.1, a random cookie per container). Without
`--rpc` those lines are skipped, saying so.

## Getting started

Erlang and Elixir versions are pinned in `.tool-versions`. With [mise](https://mise.jdx.dev):

```sh
mise install
(source tools/dev/env.sh && dev_db_up)   # Postgres for the healer (random password, tools/dev/keys)
tools/ci.sh                  # format, compile, credo and tests for every project
tools/dev/patient_zero.sh    # patient_zero in IEx, with background traffic
```

In IEx:

```elixir
PatientZero.status()
PatientZero.Faults.inject(:crash_loop)       # OTP restarts the worker, then gives up
PatientZero.status()                          # orders_running: false, queue growing
HealProbe.run(:quarantine_message)
HealProbe.run(:restart_child, %{supervisor: PatientZero.Supervisor, child: PatientZero.Orders.Supervisor})
PatientZero.status()                          # healed
```

See it work end to end:

```sh
tools/dev/healer.sh                                      # terminal 1
tools/dev/see.sh                                         # terminal 2
```

The crash loop becomes one crash incident plus a critical "supervisor gave
up" incident, and the slow dependency becomes one incident of payment timeouts.

On Kubernetes, with a Go service (uses its own `heals` kind cluster and
kubeconfig, `~/.kube/heals-kind`; your current kubectl context is untouched):

```sh
tools/dev/kind.sh                 # once: cluster + the Go SDK's checkout example
tools/dev/healer.sh --plaintext-act   # terminal 1: heal-k8s may act over loopback
tools/dev/k8s-probe.sh            # terminal 2: heal-k8s
tools/dev/k8s-break.sh crash      # terminal 3: or oom; "fix" restores it
```

A crash loop becomes one crash incident for `deployment/checkout` /
`container/app` (OOM kills arrive with reason `OOMKilled`), plus a readiness incident.

From tools you already run (healer HTTP ingest on `127.0.0.1:7480`):

```sh
tools/dev/ingest-demo.sh          # sample Alertmanager and OTLP JSON payloads
```

- **Alertmanager:** add a webhook receiver pointing at
  `http://<healer>:7480/ingest/alertmanager`; label alerts with
  `heals_patient: <name>` (optional `heals_subject`, `heals_kind`). An
  Alertmanager shared by several patients needs no special route: a
  notification is split by each alert's `heals_patient`. Each alert is
  checked (32 levels, 50,000 values) and decoded on its own, so one past a
  bound or with a field of the wrong type is left out alone; an alert for a
  patient the token may not report for is refused; and the alerts kept
  share 50,000 values by patient (fair share, at most twice that in all),
  so one patient's flood leaves the others theirs. Each patient's signals
  are charged to its own bucket, and alerts left out past a patient's share
  are logged within that patient's log budget; refused and malformed alerts
  within the sender's. The 4 MB body limit is still the whole
  notification's: if one patient's alerts can be very large (long label or
  annotation values), bound them at the source (Prometheus
  `label_value_length_limit`, `sample_limit`), or still group the route by
  `heals_patient`. A body that isn't a JSON object with a well-formed
  `alerts` array is refused whole (`400`), and one over 4 MB with `413`,
  both logged with the sender.
- **OpenTelemetry:** export OTLP/HTTP to `http://<healer>:7480`, protobuf
  (the default) or JSON, gzip allowed (`OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf`;
  OTLP/gRPC isn't served). Error logs and error spans become signals; the
  patient is the `heals.patient` resource attribute or `service.name`. A
  resource that names either of them more than once is skipped and counted
  as rejected. OTLP JSON is taken only from a token for one patient (or
  tokenless loopback ingest); a sender for several patients, the short-form
  `HEALS_INGEST_TOKEN` included, exports protobuf, and its JSON gets `415`.
- The patient name comes from the sender's payload. A collector or
  Alertmanager shared by several patients' apps forwards whatever name an
  app sets, so it must set `heals.patient` (or the `heals_patient` label)
  itself from a source it trusts, overwriting the app's; better still, give
  each patient its own token, scoped to that patient.
- Set `HEALS_INGEST_TOKEN` to require `Authorization: Bearer <token>` (one
  token for every patient), or `HEALS_INGEST_TOKENS="checkout,payments=<token>;*=<token>"`
  so each token reports only for its own patients. Off loopback, ingest needs
  TLS and a token; an empty token is refused. Ingest can't send the probe
  kinds `crash` and `supervisor_gave_up` unless allowed (`allow_probe_kinds`,
  or a token's `probe_kinds: true`), and a request carries at most 500 signals
  the token may send, shared evenly between the request's patients.
- Each token is one sender (principal): the short form is `ingest:token`; a
  `tokens:` entry is `ingest:<id>` with its `id:` (`[a-z0-9._-]`, at most 32),
  else `ingest:` and the first 12 hex digits of the token's SHA-256. Its place
  in the list never names it, so removing a token hands its principal to no
  other. Tokens (their values) and ids must be unique, or the healer doesn't
  start. Upgrading from a release that named
  entries `ingest:token-1`, `ingest:token-2`, ... by position: a runbook whose
  `senders:` names one of those needs `id: "token-N"` on that token's entry,
  or it stops matching.
- Bodies are bounded before they're decoded: gzip inflates to at most 4 MB
  (`max_inflated_bytes`), JSON nests at most 32 deep and holds at most 100,000
  values, and an OTLP protobuf holds at most 10,000 resources, scopes and
  records, counted on the wire, and repeats no singular message field (such
  as a resource or an attribute value) within one message. An OTLP protobuf
  resource, scope or record that nests too deep, holds over 10,000
  elements of its own, holds a string that isn't UTF-8, or holds a field
  the decoder refuses (a known field of the wrong wire type, a bad field
  number, a packed run cut short, an enum value that is negative as a
  32-bit integer) is left out and counted as rejected in
  the partial-success answer; the rest of the export is kept. An export
  over the item or element total shares the total first between its
  patients (as named on the wire; names the token may not report for, and
  resources that name none or repeat it, share one part), then between
  each patient's resources: the largest resources' records past their
  share are left out and counted as rejected, so one app behind a shared
  collector can't get the others' records refused, however many resources
  it splits its data into. A signal whose patient
  isn't a name the healer stores (1 to 255 bytes of UTF-8, no NUL) is
  rejected before any rate limit is charged for it. OTLP JSON over a
  bound is refused whole, which is why only a one-patient token may send
  it. A refused or trimmed export is logged with its sender, a body over
  4 MB included. The 4 MB bound holds for the whole body, before it is
  shared by patient: a collector shared by several patients bounds its
  batches below it (or batches per patient), or one app's large records
  get the whole batch refused with `413`. Within the body bound, one
  patient past the item or element totals, however far, is levelled to its
  share and its excess counted as rejected in `partial_success`; the other
  patients' records are kept.

Mutual TLS between probes and the healer (TLS 1.3, ML-KEM-1024 key
exchange, P-384 or ML-DSA-87 certificates; see `heals-dev/docs`: `15-cryptography.md`):

```sh
tools/dev/certs.sh                # dev CA, healer, patient and operator certificates
```

It prints the environment for the healer (`HEALS_TLS_CERT`, `HEALS_TLS_KEY`,
`HEALS_TLS_CA`) and the probe options. Without TLS nothing proves who a probe
is, so a plaintext probe link is an explicit opt-in, on loopback only
(`HEALS_INSECURE_LOOPBACK=1`, needed in dev too; only the tests have it on
by default), and in that mode treatments are only suggested
unless `HEALS_INSECURE_LOOPBACK_ACT=1` too. `tools/dev/healer.sh` turns on
plaintext on loopback (suggest only); `--plaintext-act` lets it act, for the
demos that need it.

Probes check the healer's identity, not just the CA and host name: its
certificate must carry the URI SAN `spiffe://heals.dev/healer` (BEAM probe
`tls: [healer_id: ...]`, heal-k8s `--healer-id` to change it). Certificates
from an older `certs.sh` lack it: run `tools/dev/certs.sh` again.

Every signed treatment step names the session it was issued for
(`TreatmentStep.session_id`, the `Welcome.session_id` of the probe the healer
bound the treatment to; protocol 1.3). A probe refuses a step for any other
session, or for none, as `replay`: a restart or reconnect starts a new
session, so a captured step can't run again, whatever its times say. A step
still queued when its session ends is refused too, never run: its result and
undo ref could no longer reach the healer. The healer serves only probes that speak 1.3 or later and refuses older ones with
`unsupported_protocol_version`; update the healer and every probe and SDK
together.

The session id belongs to one connection, whoever answers as the healer: each
`Hello` carries 16 fresh random bytes (`probe_nonce`), the healer's session id
is their hex, a ".", and 16 random bytes in hex, and a probe drops any
`Welcome` whose session id doesn't start with its own nonce. The healer
refuses a `Hello` without a 16-byte nonce (`missing_probe_nonce`).

Every probe bounds its link: connecting (TCP and TLS) and the `Welcome` each
have a 10 s deadline; a signal over 64 KiB encoded is dropped and counted, and
batches carry at most 1 MiB. The Go link and the BEAM probe also bound the
bytes they hold: the buffer to 4 MiB and the unacknowledged batches to 8 MiB
(BEAM probe `max_buffer_bytes`, `max_pending_bytes`), dropping and counting
the oldest. A message from the healer may be
at most 4 MiB (the BEAM probe: 64 KiB, refused at its length prefix, also
one already buffered when the probe starts watching the stream, and
complete within 5 s, or the stream closes; more than 8 interim headers,
trailers or errors on the stream close it too). The Go link ends a session past
1200 healer messages a minute, and heal-k8s logs at most 10 refusals a
minute per patient. Before the `Welcome`, the BEAM probe takes only a
`Welcome` or a `Refusal`: anything else ends the connection, and it
reconnects with backoff, which only a session that lasted 60 s resets. Its
refusal log lines, "finished while disconnected" included, are at most 10
a minute. A step refused before its signature was checked (too
many in flight, or the bad-signature cutoff) is remembered for its session
and refused as `replay` if it comes again; the kill switch never waits for a running step and is read
again right before a remedy runs, after the remedy's own last validation,
together with whether the step's session is still live. A plaintext healer name must resolve only
to loopback addresses, and the probe dials that address. The healer takes at
most `signals_per_second` (200) signals from one sender, in bursts up to
`signals_burst` (1000), across all its sessions, so reconnecting doesn't
refill the bucket (a multi-patient probe's certificate is one sender; any other
probe is its patient, shared by its replicas). Of a multi-patient probe's
signals, one patient's take at most `patient_signals_per_second` (50, bursts
of `patient_signals_burst`, 250), so one patient's pods can't use up what the
others need. Signals over a bucket are rejected in the `BatchAck`, which asks
the probe to send the batch again later (signals already stored are ignored
by id). The `Welcome` asks for batches (`max_batch_size`) of at most the
sender's burst (for a multi-patient probe, the patient burst), so a batch
sent again whole always fits. A multi-patient probe's certificate may have at most
`max_sessions_per_sender` (1000) sessions open, for all its patients together,
and any other certificate at most `max_sessions_per_patient` (128); a `Hello`
past that is refused (`too_many_sessions`). A probe-link message is at most
1.25 MiB, and one must finish arriving within `message_timeout_ms` (5 s): a
stream that stalls mid-message is closed (`deadline_exceeded`). Of one
certificate's streams, at most `max_incomplete_per_peer` (16) may be
inside a message at once, counted from a message's length prefix to its
last byte; a stream past it is refused (`too_many_incomplete`), so one
certificate can't make the healer hold many incomplete messages at once.
New TLS handshakes on the probe-link, ingest and approvals listeners take a
token per address (burst 1,000, then 50 a second) and per listener (burst
4,096, then 500 a second) before they start; past either, the connection is
closed before its handshake.
The probe-link and ingest TLS listeners set OTP's `log_level` to `:error`,
so a client that fails handshakes writes no log line for each. A TLS
handshake must end within `handshake_timeout_ms` (3 s). One address (an
IPv6 prefix of `handshake_ipv6_prefix` bits, default 64) may have at most
`max_handshakes_per_address` (128) unfinished at once, a wider IPv6 prefix
at most what `max_handshakes_per_ipv6_prefix` gives it (256 per /56, 512
per /48), and the endpoint at most `max_handshakes` (default an eighth of
`max_connections`, 2,048); one more ends the oldest unfinished handshake
under the bound it passed, so stalled connections can't lock out a probe. A connection counts toward its
certificate's `max_connections_per_peer` as soon as its handshake
completes, and one past it is closed then. The endpoint serves only HTTP/2
POST with content-type `application/grpc` or `application/grpc+proto` and
no `grpc-encoding`, and a `grpc-timeout`, if any, of 1 to 8 digits and a
unit that fits a timer; anything else (gRPC-Web and JSON included) is
refused without a log line. Log lines about streams (refusals, closes,
errors) are budgeted per peer (`log_lines_per_second`, `log_lines_burst`)
and for all peers (`stream_log_lines_per_second` 10, `stream_log_lines_burst`
100), and the next line written says how many were dropped. Every stream takes a token of the sender's
stream-open rate at that gate; one past the rate is answered
`RESOURCE_EXHAUSTED` (`too_many_streams`) and its connection is closed. A
connection carries at most `max_streams_per_connection` (16) streams at once.
A probe's treatment result reaches the executor rebuilt from its known
fields (detail at most 1 KiB, undo ref 256 bytes), once per step, and a
query's caller gets only its first answer. A `Hello` may carry at most 64 remedies of
16 KiB each, 64 queries, names of 255 bytes, and 64 KiB of remedies and
names in all (`hello_too_large`). The `Hello` data one sender's sessions keep
together is at most `max_hello_bytes_per_sender` (16 MiB); a `Hello` past that
is refused (`hello_budget_exceeded`).

A probe also refuses a step (as `expired`) that expired more than 30 s ago,
was issued more than 30 s in the future, is valid for more than 300 s, or was
issued before the probe's nonce store started. Keep the healer's
`step_timeout_ms` at 300 s or less (default 15 s), and
`containment_step_timeout_ms` too (default 180 s: a containment step's, which
heal-k8s answers only once the network plugin enforces it). A step that gets no answer in time is
recorded as `unknown`, not failed: a late `APPLIED` from the bound session
within `late_result_ms` (60 s) is undone, and with no answer the treatment
ends `interrupted` and the patient is frozen for that executor. The freeze,
the treatment budget and the proposal cap count one executor's treatments of
the patient (`patient`, `probe`, or one probe's principal): a patient's own
app can't use them up for heal-k8s, or heal-k8s for the app. So do the
flapping budget of a problem (`per_fingerprint`), an incident's cooldown
and the pending approval requests of a patient (`:approvals`
`max_pending_per_patient`). The gate's verdict counts only the readings of
the treatment's runbook senders and executor, as verification does: a
sender the runbook leaves out can't make the patient look degraded, nor
healthy. The BEAM probe and heal-k8s
send no answer for a step whose outcome they don't know (it overran their
deadline, a BEAM remedy raised, exited or died once it was being applied,
or a Kubernetes call timed out), so it ends this way too, never
as a failure that would be recorded as rolled back. An applied step keeps
the probe's detail (at most 1,024 bytes) in the treatment, the intent log
and the incident report; heal-k8s's `isolate_workload` uses it to say that
connections established before the policy may survive, depending on the
network plugin (unless heal-k8s runs with `--networkpolicy-ends-established`,
when its plugin ends them). A BEAM probe's event vital drops a measurement beyond
1e15 (milliseconds for times) instead of crashing its reporter; an event
whose `error:` function raises, exits or throws counts nothing, and the
vital stays attached. A BEAM probe takes at most `fingerprint_limit` (10)
signals of one fingerprint (one crash, one telemetry rule) per
`fingerprint_window_ms` (1000) and counts the rest as dropped. One
supervisor or telemetry rule adds at most `group_limit` (20) fingerprints per
`group_window_ms` (5 min); past that its signals are folded under source
`heals.folded`. A full buffer sheds from the supervisor or rule holding the
most signals first, so one repeated failure can't push out the patient's
others. Crash names never carry a pid (an unnamed supervisor is named by its
module), and a text child id or supervisor name is written in double quotes,
so it can't pose as a module. Each telemetry rule has its own subject (its
`:name`, else `rule-<n>`); two rules on one event with one subject are
refused at start. Its reconnects keep
one timer, so they never come faster than the backoff.

BEAM probes need `tls:` too, or the explicit `insecure_loopback: true` (local
development, loopback only); without either the link refuses to start.

heal-k8s takes a namespace's pods as speaking for its patient, so the right to
create pods in a patient's namespace is authority over that patient: heals
treats it as within the patient's trust boundary. Grant pod `create` there
only to whoever already deploys the patient. A single pod still can't speak
for a Deployment of several replicas: a Deployment-level symptom needs a
quorum of its current pods (see `probes/heal_k8s/README.md`).

HTTP ingest tokens are at least 32 bytes. Without any token, ingest needs
`HEALS_INGEST_INSECURE_LOOPBACK=1` (on in test; `tools/dev/healer.sh
--tokenless-ingest` sets it, and without that flag the script makes a random
ingest token), stays on loopback, and refuses requests whose `Host`
isn't a loopback name. After ten failed tokens in a minute from one address,
further wrong tokens from it get `429` for the rest of that minute; a valid
token still gets through. Each sender (a token, or tokenless loopback ingest) has its own
rate: 50 requests and 200 signals a second, with bursts of 200 and 2000
(`:http_ingest` `rate_limit`). A sender allowed for several patients (a
shared collector's token) also has a share for each patient,
`patient_signals_per_second` 50 with bursts of 500, so one app behind it
can't use up what the others need. Signals over it are rejected; a request
with nothing but such signals, or over the request rate, gets `429` with
`Retry-After`.

Both HTTP listeners (ingest and the approvals API) count connections per
remote address (an IPv6 /64) as they accept them, before TLS:
`max_connections_per_address` 128 for ingest and 32 for the API; one past
it is closed. An IPv6 client is also counted by its /56 and /48
(`max_connections_per_ipv6_prefix`: 256 and 512 for ingest, 64 and 128 for
the API), and the listener's total (`max_connections`, 4,096 for ingest and
1,024 for the API) is 32 addresses' shares. A request (headers and body) must be in within
`request_timeout_ms` (60 s ingest, 30 s API) of the connection or of the
previous answer, a connection serves at most `max_requests_per_connection`
(100), and HTTP/2 isn't served. An answer sent before the body was read
(401, 403, 404, 413, 415, 429) closes the connection, so a refused body is
never read.

Behind a proxy, set `trusted_proxies` (CIDRs, empty by default;
`HEALS_APPROVALS_TRUSTED_PROXIES` and `HEALS_INGEST_TRUSTED_PROXIES`, such
as `127.0.0.2/32`) and the healer separates the clients itself. A request
from a trusted proxy counts under its client's address: the rightmost
address in `forwarded_header` (`x-forwarded-for`, or `forwarded`;
`HEALS_APPROVALS_FORWARDED_HEADER`, `HEALS_INGEST_FORWARDED_HEADER`) that
is not itself a trusted proxy. That address keys the rate buckets and the
failed-token and failed-proof buckets, and while the request is handled it
holds one of the client's `max_connections_per_address` (past them, `429`
before the body is read). The proxy's own connections are not held to one
address's share, only to `max_connections_per_proxy` (unset by default) and
`max_connections`, and `request_timeout_ms` still bounds each request. So
one client behind the proxy can't hold the others' connections, and
approvers keep approve, deny and the kill switch. List only addresses that
the proxy alone connects from (on loopback, give the proxy its own source
address, such as nginx's `proxy_bind 127.0.0.2`): any other client there
could name whatever address it likes. The proxy must overwrite or append to
the header it writes, and send each request's headers in one piece.
Without `trusted_proxies`, or behind a tunnel that writes no forwarding
header, every client behind it shares one address's connections, so one
client can hold them all and lock the others out; raising
`max_connections_per_address` doesn't help. Such a proxy, if less-trusted
clients can reach it, must limit connections per client and buffer each
request itself.

Revoke a probe certificate before it expires with `HEALS_DENY_IDS` (SPIFFE
URIs) or `HEALS_DENY_SERIALS` (hex serials), comma separated (spaces around
entries are ignored; an entry that isn't a `spiffe://` URI or hex stops the
healer from starting, and so does a `spiffe://` entry that names no identity
this healer accepts: another trust domain, or a path other than
`/patient/<name>` or `/probe/<id>`). A denied certificate fails the TLS handshake, and the
connections it already has close once a stream on them finds it denied or
expired. A patient has
at most 100 incidents open, one sender (an ingest token, or a multi-patient
probe's certificate) at most 500, and
all patients together at most 5000 (`:triage` `max_open_per_patient`,
`max_open_per_principal`, `max_open_total`); past any of them, signals go to
an overflow incident that no runbook acts on. A sender that fills its own
share goes to its own overflow incident, so it can't use up the global one.
A sender's share is shared fairly between its patients: at the cap, a
patient holding less than the cap divided by the number of that sender's
patients with open incidents still opens one, so the patients with the
most overflow first, and twice the cap bounds the sender in all. The same
rule (`Healer.FairShare`) shares the approval queue, the webhook queue and
the proposal cap (below). A signal whose time isn't a date-time or is
before 1970, or whose kind or severity isn't one of the protocol's, is
rejected (`{:invalid_signal, :at | :kind | :severity}`) before it reaches
the incident lock; times are stored in UTC. An incident is opened only
together with the first signal it admits. A duplicate (the same patient,
sender and signal id, such as an alert sent again after its incident
closed) opens none: its answer is the incident that holds it already.
An incident process that can't
close its incident in the database tries twice more, then ends and leaves
the row open until its next signal or the next start; incident processes
aren't restarted, so one that fails can't stop the others.

Each signal's data, from a probe or from HTTP ingest, is stored bounded: at
most 65 entries in any one map or list (a histogram's 64 bounds and 65
buckets), 512 values in all, and 16 KiB of JSON
(`:triage` `data_max_entries`, `data_max_elements`, `data_max_bytes`), with
strings cut to 4096 bytes. The rest is dropped, keeping a map's keys in sorted
order, and counted under a `"_truncated"` key in the stored data. Stored
signals are pruned by `Healer.Retention` (`config :healer, :retention`), in
batches: at most 30 days (`max_age_days`); at most 100,000 per patient
(`max_rows_per_patient`), and past that the senders with the most rows give
theirs up first, oldest first, so a flood evicts its own sender's signals; and
at most 1,000,000 per sender for all its patients (`max_rows_per_sender`),
levelled between that sender's patients, so a patient flooding a shared
sender gives up its own rows first. A
closed incident that no treatment refers to is deleted `max_age_days` after it
closed, and past `max_closed_incidents_per_patient` (10,000) for its patient
or `max_closed_incidents` (1,000,000) in all: the senders that opened the
most give theirs up first, oldest first (the `incidents.opener` column;
incidents from before it count as one sender), and an incident that also
holds another sender's signals isn't deleted on its opener's account, so a
flood of new incidents evicts only its own sender's. Each bound is pruned on its own, so one that fails is logged and the
others still run, and pruning queries may take `query_timeout_ms` (5
minutes). Treatments, treated incidents, reports and the intent log are never
pruned; an incident that had no treatment gets a report only within
`:learning` `untreated_reports_per_hour` (100 for each patient) and
`untreated_reports_per_hour_total` (1000, all patients together), and
first within `untreated_reports_per_hour_per_sender` (50) of one of the
incident's senders, so one sender's flood can't use up the others' reports. A report
an operator asks for (`mix healer.learning report`) is outside that budget,
and on start the healer writes every treated incident's missing report
before any untreated one's.

Runbooks (`config :healer, :runbooks`, or a released healer's policy file,
below; see `Healer.Healing.Runbooks`) say
which kind of probe runs their treatment, by its certificate, not by the
remedies its `Hello` lists: `executor: :patient` (the default; the patient's
own in-app or SDK probe), `:probe` (a multi-patient probe such as heal-k8s),
or one probe's principal, `"probe:<id>"`. A treatment binds only to a session
of that kind. A runbook matches only an incident with a signal in the health
window from its `senders:` (`:patient`, `:probe`, `:ingest` or exact
principals; default `[executor]`), so a patient's own app can't make heal-k8s
roll back its deployment by reporting a crash for `deployment/<name>`. The
incident must hold a signal from one of them, and a symptom's namespace
(`namespace:`, `{{namespace}}`) is that of their newest signal, however many
signals other senders add to the incident. Placeholders
(`{{patient}}`, `{{source}}`, `{{subject}}`, `{{namespace}}`, ...) are
filled in one pass over the runbook's own text, so a value that contains a
placeholder is inserted as it is; a filled step with more than 4,096
bytes of params proposes nothing, and a namespace over 253 bytes counts
as none (a runbook that needs one doesn't match). A contract breach has
no namespace: a `contract:` runbook with `namespace:` or a `"namespace"`
step param stops the healer at start. One learned into the database is
refused when stored (`mix healer.learning promote` says
`:contract_namespace`, and a database constraint refuses an insert or
update of a row that isn't retired); one stored before stops the healer at
start, with a log line naming it, until it is retired (`mix
healer.learning retire <name>`). A
runbook that drives an infrastructure remedy names the exact operator
principal as executor and sender: the shipped
`checkout/crash_loop_after_deploy` runbook is `executor: "probe:k8s"`,
`senders: ["probe:k8s"]`, the principal of a certificate for
`spiffe://<domain>/probe/k8s` (`tools/dev/certs.sh`). With `:probe`, any
multi-patient probe allowed for the patient could trigger it. If your heal-k8s
certificate names another id, change both to its `probe:<id>`. On a plaintext
loopback link a probe proves nothing and counts as any kind or principal for
its patient (principal `loopback:<patient>`), so the local kind demo works.

Health contract rules take `senders:` in the same form (default the
patient's own probe, `[:patient]`; at most 8). A rule that an empty window
breaches (`absent:`, a count that 0 breaches, `missing: degraded`) is
evaluated over those senders' readings, so another sender's readings of the
vital can't hide the breach. Each round evaluates the 8 senders that
reported most recently alone, and 8 of the others in turn (of at most
1,000), so a flood of healthy readings can't hide an older sender's breach
for long. A patient whose evaluation or signal fails is skipped with a
log line, and the round goes on to the others. A vital reading whose
`value`, `count` or `errors` is over 32 bytes as text, or whose `bounds` or
`buckets` are over 2048 bytes as text, is no reading. Upgrading: a heartbeat sent through an ingest
token or an operator probe needs that sender named, for example
`senders: ["ingest:collector"]`, or the rule is breached.

A treatment that applied a containment step (`:healing`
`containment_remedies`, default `isolate_workload`, `deny_egress`,
`quarantine_pod`) is kept whatever the
verdict after the settle window, with a `contained` entry and the verdict: a
workload cut off because it may be compromised, or its siblings, crashing is
no reason to let it out again. A person lifts it (heal-k8s: delete its
`heals-isolate-<id>` or `heals-deny-egress-<id>` NetworkPolicy; a
quarantined pod's labels are recorded on it). A rollback never undoes a
containment step either, a forward-only one included: when a later step is refused or fails, the kill switch comes
on between steps, or the isolation is answered late, the other steps are
undone and the treatment ends `kept` ("containment kept; only a person
lifts it"). A final approval the gate refuses is
written to the intent log once per request, approver and reason, and a
report reads approvals and the verdict from their own entries, however many
others the treatment has. A treatment waiting for approval holds its
incident only against runbooks of its own executor; the next runbook whose
executor is free is still considered. A treatment that the patient's own
app runs doesn't hold off one by another executor (heal-k8s isolating or
rolling it back), at evaluation or at a person's final approval; a
treatment by any other executor still holds off every other, so two outside
executors never act on a patient at once. The last check before a learned
runbook runs reads its state from the database, not the runbook cache.

Security response (`Healer.Healing.Security`, `Healer.Healing.Evidence`;
`heals-dev/docs`: `23-security-response.md`): your detectors detect; heals
contains, restores known-good and leaves proof. An incident is a security
incident by rule, never by guess: it holds a signal from a sender listed
in `:healing` `security_signals` (`%{sender: "ingest:falco"}`, or narrowed
to `sources:` and/or `kinds:`, such as `%{sender: "ingest:alertmanager",
sources: ["KyvernoPrivilegedContainer"]}`), or from an HTTP ingest token
entry with `security: true`. A rule always names its exact sender, so
another sender (the patient's own app) can't make its signals pass for a
detector's. At most 64 rules, with at most 64 sources and kinds of 255
bytes each; a malformed rule stops the healer at start. For a security
incident:

- every treatment waits for a person's approval, whatever its level or the
  heal mode (the gate's `:auto` becomes `:approve`, why `security`), and
  its approval request goes out through the approval channels as any other,
  with `"security": true` in its view;
- the treatment budget (3 treatments of the patient per executor in 10
  minutes) never drops it: past the budget it waits for a person's
  approval with why `budget` (in the treatment's reason and its `proposed`
  intent log entry), and the approval that completes it is not held back by
  the budget either. Other treatments past the budget are still denied;
- the patient is frozen for auto-heal: every treatment of it, by any
  executor and for any incident, waits for approval (why
  `security_freeze`) until a person lifts it with
  `Healer.Healing.Security.lift(patient, by: "<who>")` in the healer's
  shell. Approved treatments still run: the freeze stops healing without a
  person, not the response. Freezes are kept in `security_freezes`, and
  each freeze and lift is written to the intent log. A security signal that
  arrives after a lift freezes the patient again; older ones don't;
- evidence comes first: when the bound probe offers `capture_evidence`
  (heal-k8s), the healer puts one evidence step first for each pod or
  deployment the steps name (at most 3), in the steps the approver sees
  and approves. It captures the pod spec, image digests and the
  NetworkPolicies that select the pod, and, only when heal-k8s runs with
  `--evidence-logs`, the last log lines of each container with obvious
  secrets redacted (best-effort; logs can hold secrets, so they are off by
  default), bounded by heal-k8s to 96 KiB. The healer keeps it bounded again (128
  KiB of JSON, strings at most 16 KiB) in `treatment_evidence`, writes its
  SHA-384 to the intent log (`evidence`), and only then sends the next
  step; an evidence step that brings none, or whose evidence can't be kept,
  fails and nothing acts. The incident report shows it with every string,
  log lines one by one, in a code span. The approval request never carries
  it.

heal-k8s offers the containment for it: `quarantine_pod` takes a pod out
of its Services and ReplicaSet while it keeps running (forward-only, with
the labels taken off recorded on the pod), and `deny_egress` denies a pod's
or deployment's egress with a plain NetworkPolicy (reversible); see
`probes/heal_k8s/README.md`. heal-k8s opens a session for every patient it
watches at start, so these are offered when the incident came from ingest
alone (Falco, Hubble, Kyverno).

Policy file (`HEALS_POLICY_FILE`, `Healer.Healing.PolicyFile`): a released
healer takes its runbooks, security signal rules, per-patient modes and
quiet period from a JSON file, so Compose and Helm installs set them
without rebuilding the image (`heals init` sets `HEALS_POLICY_FILE` to
`/etc/heals/policy.json` and writes a starter `healer/policy.json`). It
takes the file only signed by the operator's policy key (Signed, below).
The healer reads it when it starts, and again on `heals policy reload`
(Reload, below): after editing it, sign it (`heals policy sign`), then
reload or restart the healer (Compose: `deploy/compose/README.md`, Day
two; the chart: `deploy/helm/heals/README.md`).

```json
{
  "runbooks": [
    {
      "name": "checkout/crash_loop_after_deploy",
      "patient": "checkout",
      "kind": "crash",
      "source": "deployment/checkout",
      "executor": "probe:k8s",
      "senders": ["probe:k8s"],
      "reason": "checkout is crash-looping: return the deployment to its previous revision.",
      "steps": [{"remedy": "rollback_rollout", "params": {"workload": "{{source}}"}}]
    }
  ],
  "security_signals": [
    {"sender": "ingest:falco"},
    {"sender": "ingest:alertmanager", "sources": ["KyvernoPrivilegedContainer"]}
  ],
  "modes": {"checkout": "assist", "notifications": "autopilot"},
  "quiet_after_ms": 300000
}
```

The keys are those of the compiled-in config, with the same meaning (see
the runbooks and security response paragraphs above):

| Key | Replaces | What it holds |
|-----|----------|---------------|
| `runbooks` | `config :healer, :runbooks` | A list of runbooks: `name` (unique; not `heals/smoke`), `patient` (`"*"` for any patient), `kind` with optional `source` and `subject`, or `contract` alone; optional `namespace`, `reason`, `executor` (`"patient"`, `"probe"`, `"patient:<name>"` or `"probe:<id>"`; default `"patient"`) and `senders` (1 to 16 of `"patient"`, `"probe"`, `"ingest"`, or `patient:`, `probe:` and `ingest:` principals; default `[executor]`); `steps`, 1 to 8 of `{"remedy": ..., "params": {...}}`, params at most 4,096 bytes of JSON using only the placeholders `{{patient}}`, `{{kind}}`, `{{source}}`, `{{subject}}` and `{{namespace}}`. |
| `security_signals` | `:healing` `security_signals` | At most 64 rules: `sender` (an exact principal) and optional `sources` and `kinds` (lists of 1 to 64 strings). |
| `modes` | `:healing` `modes` | Patient name to `observe`, `assist` or `autopilot`. |
| `quiet_after_ms` | `:triage` `quiet_after_ms` | An incident with no new signal for this long is closed: 1,000 to 86,400,000 (default 300,000, 5 minutes). |

Merge: every key is optional. A key the file has replaces the compiled-in
value whole, so `"runbooks": []` leaves no config runbooks and the image's
sample ones (`checkout/crash_loop_after_deploy`, `patient_zero/...`) apply
only if the file lists them; a key it leaves out keeps the compiled-in
value. Always kept, whatever the file says: the built-in `heals/smoke`
runbook (first), learned runbooks in the database (one whose name a file
runbook has is ignored, as for config runbooks), ingest tokens with
`security: true`, the default mode (`HEALS_AUTONOMY`) for patients `modes`
doesn't name, and the kill switch over every mode.

The file is checked at start as the compiled-in config is, and more
strictly; the first problem stops the healer with a log line that names
the file and the JSON path, never a value from it, such as `policy file
/etc/heals/policy.json: runbooks[2].executor: must be "patient", "probe",
"patient:<name>" or "probe:<id>"`. It must be a regular file (a link to
one is followed, as a ConfigMap mount is) of at most 1 MiB, UTF-8 JSON
with no key twice in one object and no key besides those above; each
runbook then goes through the start check of the compiled-in ones (a
`contract` runbook with a namespace is refused), and each rule through
`Healer.Healing.Security`'s. Values map through fixed lists; nothing in
the file becomes an atom.

The policy in force is on record: once it is checked and applied, the
healer writes one `policy_loaded` entry to the intent log at each start,
with the file's path, its SHA-256 (hex), how many runbooks, security rules
and modes it holds (for the keys it has) and the runbooks' names; nothing
else of the file, and the SHA-256 of the key that signed it (`signed_by`)
with its `key_id`. `heals doctor --rpc` shows the start of both, so
`sha256sum /etc/heals/policy.json` and the intent log can be matched to
what runs and who signed it.

Signed (`Healer.Healing.PolicySignature`, `Heals.Policy`): the healer takes
a policy file only with a valid signature by the operator's policy key,
so neither a write to the healer's config folder or its ConfigMap nor
access to its database is enough to change what heals may do.

- The policy key is ML-DSA-87, in the same key files as the step-signing
  key, and a key of its own: `heals init` makes it once (never again: a
  rerun keeps it), the private half in `heals/ca/policy.key.json` (0600,
  next to the CA key, never given to a container), the public half in
  `heals/healer/policy.pub.json`, which the healer pins
  (`HEALS_POLICY_PUBKEY`, `/etc/heals/policy.pub.json`). The healer refuses
  its own step-signing key as the policy key.
- The signature is detached, in `policy.json.sig` next to the file, over
  the file's exact bytes after the context `heals-policy-v1\n` (so a
  treatment step's signature, over a serialized step by another key, can't
  pass for a policy's, nor the other way round):

  ```json
  {"format": "heals-policy-signature-v1", "algorithm": "ml-dsa-87", "key_id": "policy",
   "key_sha256": "<SHA-256 of the raw public key, hex>", "signature": "<base64>"}
  ```

- Sign after every edit, where the policy key is:
  `heals policy sign heals/healer/policy.json` (default key
  `heals/ca/policy.key.json`, `--key`; default output
  `<file>.sig`, `--out`), and check with `heals policy verify
  heals/healer/policy.json` (default `--pub heals/healer/policy.pub.json`).
  With only the image: `docker run --rm --user "$(id -u):$(id -g)" -v
  "$PWD:$PWD" -w "$PWD" docker.io/milsiz/heals-healer@sha256:... heals
  policy sign heals/healer/policy.json`.
- `heals init` signs the starter policy it writes, and never an existing
  one: after an edit, signing is the operator's act. Its plan and output
  say whether `healer/policy.json.sig` verifies, is missing or doesn't
  verify, with the line to run.
- At start, `HEALS_POLICY_FILE` without `HEALS_POLICY_PUBKEY`, a missing,
  malformed or oversized (64 KiB) signature, a signature by another key or
  `key_id`, or one that doesn't verify (the file changed since it was
  signed) stops the healer, with a log line that says which. There is no
  setting that takes an unsigned file.
- Key custody: keep `ca/policy.key.json` with the operator, like the CA
  key, and off the healer's host if you can (sign on a workstation, copy
  `policy.json` and its `.sig` over). On Kubernetes the public key is in
  the `heals-healer-keys` Secret, apart from the policy's ConfigMap, so
  whoever may change the ConfigMap can't pin a key of their own; on a
  single host the healer's files are one folder, so the protection there
  is as good as who can write `heals/healer/`.
- Rotating the key: move the old `ca/policy.key.json` and
  `healer/policy.pub.json` aside, run `heals init` again (it makes a new
  pair, and doesn't sign the existing policy), `heals policy sign` the
  policy with the new key, and restart the healer (on Kubernetes, `kubectl
  apply` the new `k8s/` first). The old signature no longer verifies. A
  new key always needs a restart: a reload refuses it.

Reload (`Healer.Healing.PolicyFile.reload/1`): `heals policy reload`
(through the approvals API, `POST /v1/policy/reload`, with the token in
`operator.env` as for `heals kill-switch`) has the healer read the policy
file, its signature and the pinned public key again, as at start, and put
the policy in force without a restart. It needs the `policy_reload` role
(scope `*` only); `heals init`'s default admin has it. An approver
imported before this role existed keeps its roles (`approvers.json` never
changes an existing approver): grant it with the healer's own CLI, for
example `bin/healer rpc 'IO.puts(elem(Healer.Approvals.CLI.run(["add",
"admin", "--by", "<you>", "--role", "*=approve", "--role", "*=deny",
"--role", "*=kill_switch", "--role", "*=policy_reload"]), 1))'`.

- All four settings change at once, and a key the new file leaves out
  goes back to the compiled-in value (not the previous file's). New
  incidents and proposals use the new policy; treatments already proposed
  or running keep their signed steps, an open incident keeps the quiet
  period it started with, and a pending approval whose runbook changed is
  void, as for any runbook change. Learned runbooks, `heals/smoke`, the
  kill switch and ingest tokens are not touched.
- Refused, with the policy in force kept, on anything that would stop the
  healer at start (an unsigned or wrongly signed file, bad JSON, an invalid
  runbook, a missing file or key), with too many security rules together
  with the ingest tokens', without a policy file at start, and when the
  public key is not the one pinned at start: a new policy key needs a
  restart, so swapping the key and re-signing can't happen unseen. The
  refusal says why (`refused (409): the healer kept the policy in force:
  ...`).
- The same bytes as the policy in force: `Unchanged`, nothing written.
- Recorded: `policy_reloaded` in the intent log (the old and new SHA-256,
  the signing key's SHA-256, the counts and runbook names, who asked),
  written before the policy is applied; a refusal writes
  `policy_reload_refused` (who asked and the reason, never the file's
  contents), at most 5 at once and then one a minute per approver.
  `heals doctor --rpc` shows the policy in force.
- Where the files come from: on Kubernetes the chart mounts the
  ConfigMap and Secret in a projected volume (no `subPath`), so after
  `kubectl apply` the kubelet updates the files in place, within about a
  minute: reload after that. On Compose each file is bind-mounted on its
  own, and a bind mount keeps the file it was given: `heals policy sign`
  and most editors replace the file, which the container then doesn't see
  (checked with Docker Desktop: the file disappears from the container; on
  Linux it keeps the old one). A reload there is refused or unchanged, and
  the old policy stays in force; recreate the healer instead
  (`deploy/compose/README.md`, Day two).

Approvals (`Healer.Approvals`, the `heals` CLI and the approvals API): the
API's rate limits and its failed-token lockout count an IPv6 client by its
/64. Past its address's limit, a request still gets through on a known
credential: an OIDC token only if its signature verifies against keys the
healer already holds (never fetched on that path), charged to its own
issuer and subject; a personal token whose id is in the healer's
in-memory set of active token ids (read at start, at most 100,000, and
kept on issue, revoke and disable), so made-up ids can't drain anything a
real token needs. Failed OIDC checks past that limit are
charged per approver identity and address for an identity that signed in
since the start or that an active OIDC link names (by subject; the same
in-memory set holds them), else per address (`failed_proofs_per_second`,
`failed_proofs_burst`), and always for all addresses
(`failed_proofs_total_per_second`, `failed_proofs_total_burst`). When those
buckets are empty a token is still checked, but only
`unproven_checks_at_once` (1) at a time, each waiting at most
`unproven_checks_wait_ms` (1000) for its turn before `429`, so forged
tokens can't lock an approver out of deny and the kill switch; only a token
whose signature holds gets through. A token already proved isn't checked
again. The OIDC issuers' keys are read at start. The approvals API's
buckets have a table of their own, apart from ingest's. An OIDC subject is UTF-8 text of at
most 255 bytes with no control characters. `revoke` and `disable` record a
time that `save` and `link_oidc` keep: OIDC tokens issued at or before it
are refused, and approvals given before it no longer count, a webhook
callback included: it counts only if signed more than the callback skew
after that time, also when it arrives after the approver is restored.
`revoke` of an approver id that doesn't exist is refused (`not_found`). An approval
counts only while the credential it was given with is unrevoked, so it
stops counting when `issue_token` replaces that token. An API approval
with no credential (one an older healer recorded while the migrations ran)
doesn't count; OIDC by email records `"email"`. `GET /v1/approvals` lists
at most 200 pending requests, each patient's in turn, with `total` and
`truncated`, and `heals approvals` says when it shows only some (use
`--patient`). A proposal and its approval request are charged to a sender
the runbook allows whose signals are in the incident and that still has
room, the opener first; they are refused only when none has room. An approver who
approved may still deny, which ends the request. A person's proposals have
their own `max_pending_per_patient` room, under the shared
`max_pending_total`. The approval queue's per-sender share
(`max_pending_per_principal`) is shared fairly between that sender's
patients, and a patient's share between the senders charged; the webhook
queue's per-sender share (`max_queue_per_principal`) between patients and
a patient's (`max_queue_per_patient`) between executors, a person's
proposals apart; and the proposal cap (`proposals_per_patient`) of a
patient and executor between the senders whose signals proposed them
(the `treatments.principal` column; older rows count as one sender). A
sender is also charged at most `proposals_per_principal` (100) proposals in
the budget window across all its patients, shared fairly between them, so
made-up patient names get no proposal room of their own (the healer's own
contract sender is exempt). Each
admits past its cap a party below its fair share, up to twice the cap;
`max_pending_total`, `max_queue` and `max_queue_per_webhook` stay hard.
An OIDC token counts as issued after a revocation only when its `iat` is
more than `skew_s` (60 s) later, so a fast identity provider clock can't
bring back a token issued before it. A relayed approval counts only while
the approver still lists that webhook in `relays` and the webhook channel
is in `channels`. A channel that isn't in `channels` takes no answers
either: a webhook callback gets `403 unknown_webhook`, and the API's
approve and deny `403 channel_off` (the shell always answers; the kill
switch route doesn't depend on `channels`). Upgrading runs a repair
migration: an approver revoked before `approvers.revoked_at` existed is
marked revoked from the intent log, and an approval on a still pending
request given before approvals recorded their credential no longer counts.
A later repair sets each approver's revocation time (and its credentials')
from the newest revoke or disable in the intent log, also for one restored
before the upgrade.
Approval advice names the newest similar incident that had a treatment,
however many untreated ones came after it. A pending request is checked against its runbook as
filled for the treatment's own namespace, so a signal from another
namespace doesn't void it.

An approval that completes a request while the patient's executor is busy
with another treatment (applying it, or in its settle window) is recorded
and queued. The API answers `200` with `state: "queued"`, `heals approve`
says so, and the shell's `approve/2` returns `:queued`. The request stays
pending, with an `approval_queued` entry in the intent log. When a
treatment of the patient finishes, and at each approvals sweep, the healer
takes the queued requests in order and checks each again: still pending,
in time, the same plan, its approvals still counting, then the gate. It
starts if they pass. It keeps waiting while the executor is busy or its
probe is gone. It expires at its usual expiry. If the gate refuses for
another reason (kill switch, frozen, budget, verdict), the request is void
with why `gate refused at start: <reason>`. Anyone may still deny it. A
patient has at most 3 queued requests (`:approvals`
`max_queued_per_patient`); past that an approval is refused with `409
queue_full` and nothing is recorded. The queue is the database's: a
restart keeps it.

Production (`MIX_ENV=prod`) settings the healer refuses to start without:
`HEALS_SIGNING_KEY`, `HEALS_INTENT_LOG_KEY` (at least 32 bytes; keys the
intent log's HMAC-SHA-384 chain; also needed in dev, where the dev scripts
make a random one in `tools/dev/keys/intent_log.key`, and the tests'
published key stops the healer anywhere else; a dev database whose intent
log was written with the old fixed dev key wouldn't verify, so
`tools/dev/healer.sh` and `tools/dev/ask.sh` find one, and drop and make
the dev database `heals_dev` again with a one-line notice; no other
database is touched), and `HEALS_DB_CA` for a database that isn't on loopback. The check
reads `DATABASE_URL` as Ecto does, query included, so `?ssl=false` or
`?hostname=` can't get around it. With no host configured, the
check reads `PGHOST` (else `localhost`) as Postgrex would and pins it; a Unix
socket counts as local. The intent
log is append-only in the database too; keep its head (logged on every append
as `intent log head seq=... hash=...`) somewhere outside Postgres and check it
with `Healer.Healing.IntentLog.verify(anchor: ...)`, or give it to the healer
as `HEALS_INTENT_LOG_ANCHOR=<seq>:<hash>` so it is checked at every start. At
start the kill switch is restored from the newest kill-switch entry only if
the chain after it holds up to the head (and reaches the anchor, when one is
set); otherwise the switch stays on. Entries from before the key
(`alg: "sha384"`) verify only up to `:intent_log, legacy_unkeyed_until:`
(default 0), so a chain rewritten without the key never verifies. A signing
key file that isn't JSON is reported by its error's position
(`{:invalid_json, position}`), never with its contents.

Ask a running app what's going on (read-only):

```sh
tools/dev/ask.sh                  # starts the healer; run patient zero alongside
```

It answers `vm`, `top_processes` (by memory, mailbox or reductions),
`process_info` and `supervision_tree`: counters and names only, never process
state or messages. A `supervision_tree` answer holds at most 100 children a
supervisor and 1000 in all, ids cut to 200 bytes, at most about 128 KiB in
all, and says `"truncated": true` when it left some out; a supervisor of more than 1000
children is answered with its counts only, and one `supervision_tree`
query runs at a time. Control characters in a child id or supervisor name
are replaced (U+FFFD) and names cut to 200 bytes, and a signal the probe
can't make is counted as dropped. `restart_child` tries a failed start
once more; a child left down is answered as a partial change
(`{:error, {:partial, reason}}`), which the probe leaves unanswered, so the
treatment ends `interrupted` and the patient is frozen. `restart_child` refuses a
supervisor whose children have no ids (DynamicSupervisor, Task.Supervisor,
`:simple_one_for_one`) and the child `:undefined`, before it asks the
supervisor anything (`{:dynamic_children, sup}`).

Learning down the ladder (`Healer.Learning`; `heals-dev/docs`: `19-learning.md`):

```sh
tools/dev/learning-demo.sh        # starts its own healer; stops it at the end
```

A human proposes a treatment for an incident no runbook treats
(`Healer.Healing.propose/3`) and approves it (`Healer.Healing.approve/2`);
kept after verification, it becomes a runbook candidate. Only a human
promotes it (`mix healer.learning promote <id> --by <name>`) to a learned
runbook, which starts in `assist`: every run waits for approval. It
graduates to `auto` only if `config :healer, :learning, auto_after:` allows
it (default off), and drops back after rollbacks. When an incident closes the
Scribe writes an immutable report (`mix healer.learning report <incident>`);
`mix healer.learning similar <incident | text>` lists past incidents like it.

In Phase 1 a human still applies the fixes. Later phases detect, decide and apply those
same remedies automatically, inside the guardrails in `heals-dev/docs`: `05-safety-and-guardrails.md`.
