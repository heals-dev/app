# heals on a single host (Docker Compose)

The healer and its Postgres on one machine, from the signed release image
and what `heals init` writes. The design, and the other install paths, are in
heals-dev/docs `24-installation.md`.

Status: written against the release images and `heals init` (app branch
`install`); not yet run end to end against a published image.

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
  `env_file` with `required:`), or Docker Desktop.
- `cosign` 2 or later, to verify the image.
- The `heals` CLI, for `heals init` and `heals doctor`.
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

Put it in `.env` (copy `.env.example`):

```sh
HEALS_HEALER_IMAGE=docker.io/milsiz/heals-healer@sha256:<the digest above>
```

## 2. Make the configuration

In this folder (or a copy of it, such as `/opt/heals`), make the database
password first, then let `heals init` put it into `DATABASE_URL`. The host is
`127.0.0.1`: the healer reaches Postgres over loopback, so no `--db-ca`.

```sh
umask 077
mkdir -p heals && openssl rand -hex 32 > heals/db.password
heals init --out heals --yes \
  --name healer.example.com --name localhost \
  --patient checkout --sender alertmanager:checkout --approver alice \
  --database-url "ecto://heals:$(cat heals/db.password)@127.0.0.1:5432/heals"
```

`--name` must include every name probes and senders use for this host, and
`localhost` for `heals doctor` on the host itself. Keep `heals/ca/` (the CA
key) somewhere safe and off this machine if you can: it is never mounted.

On Linux, the containers' users must be able to read what is mounted. The
files stay 0600 and their folders 0700; only the owner changes:

```sh
sudo chown -R 10001:10001 heals/healer     # the healer (uid 10001)
sudo chown 70:70 heals/db.password         # Postgres (uid 70)
```

Docker Desktop on macOS and Windows maps ownership itself; skip that there.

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

```sh
set -a; . heals/operator.env; set +a
export HEALS_URL=https://localhost:7490
heals doctor --rpc 'docker compose exec -T healer /app/bin/healer rpc' --smoke --patient checkout
```

Every line should be `pass` (or `skip`, saying why). `--rpc` lets the healer
check its intent log, signing key, linked probes and listeners from inside
its container; `--smoke` runs one read-only query through a linked probe of
`--patient`, so link a probe first (its certificate is in `heals/probes/`).
Keep the intent log head that doctor prints somewhere else, and set it as
`HEALS_INTENT_LOG_ANCHOR` in `heals/healer.env`.

## Day two

- **Upgrade:** verify the new tag, put its digest in `.env`,
  `docker compose up -d`. The healer migrates at start; back up first.
- **Back up:** `docker compose exec -T db pg_dump -U heals heals > heals.sql`,
  and the `heals/` folder (it holds secrets: encrypt the copy).
- **Add a patient, sender or approver:** run `heals init` again in the same
  folder with the new flags, `chown` again on Linux, and
  `docker compose up -d --force-recreate healer`.
- **Stop healing at once:** `HEALS_KILL_SWITCH=1` in `heals/healer.env` and
  recreate the healer, or `heals kill-switch on` through the API.
- **Uninstall:** `docker compose down` keeps the data;
  `docker compose down -v` deletes the database too.
