# heals on a single host (Docker Compose)

The healer and its Postgres on one machine, from the signed release image
and what `heals init` writes. The design, and the other install paths, are in
heals-dev/docs `24-installation.md`.

Status: run end to end from the published, signed v0.1.0-rc.4 image:
`heals init` from the image, both services healthy with read-only root
filesystems, a patient_zero probe linked over mutual TLS, and every `heals
doctor --rpc --smoke` line `pass`.

| Service | Image | User | Listens |
|---|---|---|---|
| `db` | `postgres:17-alpine` (17.12), pinned by digest | 70 | 127.0.0.1:5432 only |
| `healer` | `docker.io/milsiz/heals-healer@sha256:...`, the digest you verified | 10001 | 7443 probe link, 7480 HTTP ingest (published); 7490 approvals API (not published) |

The healer runs in Postgres' network namespace, so it reaches the database
over loopback: the healer refuses plaintext to any other host, and no one
else can reach this Postgres. Both containers run as their non-root users,
with a read-only root filesystem, no capabilities and `no-new-privileges`.

## Requirements

- Linux with Docker Engine 25 or later and Compose v2.24 or later (for
  `env_file` with `required:`, and secrets owned by a container's user), or
  Docker Desktop.
- `cosign` 2 or later, to verify the image.
- Nothing else: the healer image carries the `heals` CLI (`heals init`,
  `heals doctor`) and the `openssl` it makes certificates with.
- 2 CPUs, 2 GB of memory, 10 GB of disk for Postgres to start with.
- Probes and senders must reach this host on 7443 and 7480.

## 1. Verify the image

Run the healer only by a digest that verifies. `cosign verify` prints it:

```sh
tag=v0.2.0
id="https://github.com/heals-dev/app/.github/workflows/release-images.yml@refs/tags/$tag"
cosign verify docker.io/milsiz/heals-healer:$tag \
  --certificate-identity "$id" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  | jq -r '.[0].critical.image."docker-manifest-digest"'
```

Put it in `.env` (copy `.env.example`), and in your shell for the next step:

```sh
HEALS_HEALER_IMAGE=docker.io/milsiz/heals-healer@sha256:<the digest above>
```

## 2. Make the configuration

In this folder (or a copy of it, such as `/opt/heals`), run `heals init`
from the image itself, as your own user, with this folder mounted at the
same path (so the paths it writes are right on the host too):

```sh
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:$PWD" -w "$PWD" "$HEALS_HEALER_IMAGE" \
  heals init --out heals --yes \
  --name healer.example.com \
  --patient checkout --sender alertmanager:checkout --approver alice
```

It writes everything into `heals/` (every folder 0700, every secret 0600,
and a `.gitignore` that keeps it out of git), including `heals/db/password`,
a random password for this Postgres, and the matching `DATABASE_URL`
(`127.0.0.1:5432`: the healer reaches Postgres over loopback, so no
`--db-ca`). `--plan --json` shows what it would write first. It also
writes `heals/healer/policy.json`, the healing policy, valid and empty (no
runbooks, security rules or per-patient modes), only if there is none,
signed with the policy key it makes once, `heals/ca/policy.key.json` (keep
it with the CA key): edit it for your patients, and sign it (Day two).

`--name` must include every name probes and senders use for this host;
`localhost` is added for `heals doctor` here (`--operator-url` changes that).
Keep `heals/ca/` (the CA key) somewhere safe and off this machine if you
can: it is never given to a container.

No `chown`: Compose gives the healer its files, and Postgres its password,
as secrets copied into each container and owned by its user (uid 10001,
uid 70). On the host they stay yours, 0600.

## 3. Start

```sh
docker compose -f compose.yaml -f compose.operator.yaml up -d
docker compose ps        # both healthy
```

At each start the healer migrates the database, then imports the approvers
in `approvers.json` that it doesn't have yet (one it has is left as it is, so
a revoked token never comes back), then starts.

`compose.operator.yaml` publishes the approvals API on `127.0.0.1:7490` only,
for the CLI on this host. Leave it out if no one runs `heals` here; reach the
API through an SSH tunnel or a reverse proxy otherwise.

## 4. Check: heals doctor

From inside the healer's container, with the CLI it carries; your token
goes in on stdin, for this command only (never an argument):

```sh
docker compose exec -T healer \
  heals doctor --token-file /dev/stdin --url https://localhost:7490 --ca /etc/heals/tls/ca.crt \
  --rpc '/app/bin/healer rpc' --smoke --patient checkout < heals/tokens/approvers/alice.token
```

Every line should be `pass` (or `skip`, saying why). `--rpc` lets the healer
check its intent log, signing key, linked probes, policy file and listeners
from inside its container. `--smoke` runs a real heal of `--patient` that changes
nothing (one `smoke_noop` step, applied, verified, kept, each stage timed):
it needs a probe of that patient linked (its certificate is in
`heals/probes/`) that offers `HealProbe.Remedy.SmokeNoop`, and runs at most
once per patient every 10 minutes. Keep the intent log head that doctor
prints somewhere else, and set it as `HEALS_INTENT_LOG_ANCHOR` in
`heals/healer.env`.

With `compose.operator.yaml`, the `heals` CLI on the host works too:
`set -a; . heals/operator.env; set +a; heals doctor` (`operator.env` holds
absolute paths: after moving the folder, run `heals init` in it again). That needs the CLI
installed (`mix escript.build` in `apps/heals_cli`), or the image's, given
the environment and the host's network:
`docker run --rm -i --network host --user "$(id -u):$(id -g)" -v "$PWD:$PWD" -w "$PWD" -e HEALS_URL -e HEALS_CA -e HEALS_TOKEN_FILE "$HEALS_HEALER_IMAGE" heals doctor`
(without `--rpc`: the image has no `docker` to reach the healer's node).

## Link a probe

`heals init --patient <name>` wrote the probe's certificate and key
(`heals/probes/patient-<name>.crt`, `.key`), the CA (`heals/probes/ca.crt`)
and the healer's public signing key (`heals/probes/healer.pub.json`). Give
them to the patient's probe, with this host's address as `--name` named it.
Added a patient later? Run `heals init --patient <name>` again in the same
folder and recreate the healer (Day two).

A BEAM patient (`heal_probe`), in its supervision tree:

```elixir
{HealProbe,
 patient: "checkout",
 healer: "healer.example.com:7443",
 tls: [
   certfile: "/etc/heals-probe/patient-checkout.crt",
   keyfile: "/etc/heals-probe/patient-checkout.key",
   cacertfile: "/etc/heals-probe/ca.crt"
 ],
 healer_keys: ["/etc/heals-probe/healer.pub.json"],
 remedies: [HealProbe.Remedy.RestartChild, HealProbe.Remedy.SmokeNoop]}
```

`HealProbe.Remedy.SmokeNoop` is what `heals doctor --smoke` heals with
(`smoke_noop`, which does nothing); heal-k8s offers it too
(`--offer-smoke`), and the Go, Python and Rust SDKs (heals-dev `sdk-go`,
`sdk-py`, `sdk-rs`) with an opt-in helper. They take the same three files;
see their READMEs. Without `healer_keys` the probe links and streams signals
but runs no treatment.

To try it, run this repository's patient_zero from its image
(`docker.io/milsiz/heals-patient-zero`, verified as the healer's), which
reads the link from its environment (`patients/patient_zero/config/runtime.exs`).
`--add-host` points the healer's name (`--name` above) at this host, where
the probe link is published:

```sh
heals init --patient patient_zero ...   # then recreate the healer, if it is already running
docker run -d --name patient-zero --user "$(id -u):$(id -g)" --add-host healer.example.com:host-gateway \
  -v "$PWD/heals/probes:/etc/heals-probe:ro" \
  -e HEALS_HEALER=healer.example.com:7443 -e HEALS_PATIENT=patient_zero \
  -e HEALS_TLS_CERT=/etc/heals-probe/patient-patient_zero.crt \
  -e HEALS_TLS_KEY=/etc/heals-probe/patient-patient_zero.key \
  -e HEALS_TLS_CA=/etc/heals-probe/ca.crt \
  -e HEALS_HEALER_KEYS=/etc/heals-probe/healer.pub.json \
  docker.io/milsiz/heals-patient-zero@sha256:...
```

It runs as your user, since the key is 0600 and yours. From a checkout,
`mix run --no-halt` in `patients/patient_zero` with the same variables does
the same.

Then `heals doctor ... --smoke --patient patient_zero` (step 4) lists it
under `probes` and heals it, in about 40 seconds (the settle window).

## Day two

Started with `compose.operator.yaml` (step 3)? Give every `docker compose`
command below the same `-f compose.yaml -f compose.operator.yaml`: without
it Compose recreates `db` without the approvals API's port, and the `heals`
CLI on this host can no longer reach `127.0.0.1:7490`.

- **Upgrade:** verify the new tag, put its digest in `.env`,
  `docker compose up -d`. The healer migrates at start; back up first.
- **Back up:** `docker compose exec -T db pg_dump -U heals heals > heals.sql`,
  and the `heals/` folder (it holds secrets: encrypt the copy).
- **Add a patient, sender or approver:** run `heals init` again in the same
  folder with the new flags, and
  `docker compose -f compose.yaml -f compose.operator.yaml up -d --force-recreate healer`.
- **Rotate the healer's certificate:** remove `heals/healer/tls/healer.*`,
  run `heals init` again, and recreate the healer: it reads its files at
  start.
- **Change the healing policy:** edit `heals/healer/policy.json` (runbooks,
  security signal rules, per-patient modes, the quiet period; the repository
  README, Policy file), sign it with the policy key, and recreate the
  healer:

  ```sh
  docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:$PWD" -w "$PWD" "$HEALS_HEALER_IMAGE" \
    heals policy sign heals/healer/policy.json
  docker compose -f compose.yaml -f compose.operator.yaml up -d --force-recreate healer
  ```

  The healer takes the policy only with a valid `policy.json.sig` by the key
  `heals/healer/policy.pub.json` names; `heals policy verify
  heals/healer/policy.json` checks it first. Compose gives the three files
  to the healer as secrets under `/etc/heals` when it creates the
  container, each bound to the file as it was then: recreate the healer,
  as for any file in `heals/healer/`. `heals policy reload` (the repository
  README, Reload) doesn't help here: signing replaces `policy.json.sig`,
  which a running container doesn't see, so the reload is refused or
  unchanged and the old policy stays in force. A bad or unsigned file stops the healer;
  `docker compose logs healer` says why (the JSON path of a problem, or
  which signature check failed). `heals doctor --rpc` (step 4) shows the
  SHA-256 of the file loaded and the key that signed it (`policy` line).
  Better: keep `heals/ca/` off this host, sign where it is, and copy
  `policy.json` and `policy.json.sig` here.
  A folder made by an older `heals init` has no `policy.json`, signature or
  policy key, and Compose refuses to start without them: run `heals init`
  again in the folder first (it makes the key and signs only a policy it
  writes; sign one you already had).
- **Stop healing at once:** `HEALS_KILL_SWITCH=1` in `heals/healer.env` and
  recreate the healer, or `heals kill-switch on` through the API.
- **Uninstall:** `docker compose down` keeps the data;
  `docker compose down -v` deletes the database too.
