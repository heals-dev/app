# Sourced by the tools/ scripts. Makes mix and elixir available even when
# mise isn't activated in the shell (eval "$(mise activate zsh)"). Go-only
# runs (CI's Go jobs) need neither, so nothing here fails until mix is used.
if ! command -v mix >/dev/null 2>&1; then
  if command -v mise >/dev/null 2>&1; then
    mix() { mise exec -- mix "$@"; }
    iex() { mise exec -- iex "$@"; }
  else
    mix() { echo "mix not found: install mise (https://mise.jdx.dev) and run 'mise install' in the repo" >&2; return 1; }
  fi
fi

# dev_random_hex N: N random bytes as hex.
dev_random_hex() { od -An -tx1 -N"$1" /dev/urandom | tr -d ' \n'; }

# Distributed Erlang for the dev scripts (DEV ONLY). A node name's @127.0.0.1
# does not restrict where a node listens: by default epmd and every node
# listen on all interfaces, and anyone who has the cookie can run any code
# on the node. So epmd is told to listen on 127.0.0.1 only, and each node
# started with "ERL_AFLAGS=$HEALS_DEV_DIST" listens on 127.0.0.1 only. The
# cookie is never a flag: erlexec copies ERL_AFLAGS into the emulator's
# arguments, where `ps` shows them to other local users. Each node reads it
# from ~/.erlang.cookie instead, which Erlang makes random on first use and
# readable by its owner only (and refuses to use otherwise). An epmd already
# running keeps the address it was started with: stop it (`epmd -kill`) if
# `lsof -iTCP:4369` shows it on more than 127.0.0.1.
export ERL_EPMD_ADDRESS=127.0.0.1
HEALS_DEV_DIST="-kernel inet_dist_use_interface {127,0,0,1}"

# The dev Postgres password (DEV ONLY, tools/dev/compose.yml): random, in
# tools/dev/keys/postgres.password (0600), never a fixed public one: the
# playground's pods can reach the host's loopback, where Postgres listens.
# dev_db_password exports it as HEALS_DB_PASSWORD (which the healer's dev and
# test config also read, then that file); dev_db_up starts Postgres with it.
# HEALS_DB_PASSWORD set already wins. A Postgres volume made before this file
# existed keeps its old password, which is used then, with a warning; to
# move to a random one: docker compose -f tools/dev/compose.yml down -v
# (this drops the dev databases), then run any dev script again.
HEALS_DEV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dev_db_password() {
  # Every script that starts a dev healer gets here first.
  dev_intent_log_key
  [ -n "${HEALS_DB_PASSWORD:-}" ] && { export HEALS_DB_PASSWORD; return 0; }
  local file="$HEALS_DEV_DIR/keys/postgres.password"
  if [ -f "$file" ]; then
    HEALS_DB_PASSWORD="$(cat "$file")"
  elif docker volume inspect heals-dev_pgdata >/dev/null 2>&1; then
    echo "warning: the dev Postgres volume predates tools/dev/keys/postgres.password and keeps its" \
      "old fixed password; to make it random: docker compose -f tools/dev/compose.yml down -v" >&2
    HEALS_DB_PASSWORD=heals-dev-only
  else
    (umask 077 && mkdir -p "$HEALS_DEV_DIR/keys" && dev_random_hex 24 >"$file")
    HEALS_DB_PASSWORD="$(cat "$file")"
  fi
  export HEALS_DB_PASSWORD
}

# The intent log's chain key (DEV ONLY): random, in
# tools/dev/keys/intent_log.key (0600), never the tests' fixed public one,
# which the healer refuses outside the tests. dev_intent_log_key exports it
# as HEALS_INTENT_LOG_KEY (the healer's dev config also reads that file).
# HEALS_INTENT_LOG_KEY set already wins. A new key doesn't verify an intent
# log chained with an older one: drop the dev database then.
dev_intent_log_key() {
  [ -n "${HEALS_INTENT_LOG_KEY:-}" ] && { export HEALS_INTENT_LOG_KEY; return 0; }
  local file="$HEALS_DEV_DIR/keys/intent_log.key"
  [ -f "$file" ] || (umask 077 && mkdir -p "$HEALS_DEV_DIR/keys" && dev_random_hex 32 >"$file")
  HEALS_INTENT_LOG_KEY="$(cat "$file")"
  export HEALS_INTENT_LOG_KEY
}
dev_db_up() { dev_db_password && docker compose -f "$HEALS_DEV_DIR/compose.yml" up -d --wait "$@"; }

# dev_db_ready (DEV ONLY), from apps/healer once dev_db_up has run: creates
# and migrates the default dev database (heals_dev). One whose intent log was
# chained with the tests' published key (what the dev healer used before
# tools/dev/keys/intent_log.key) can't be verified with the dev key, so the
# healer wouldn't start on it: it is dropped and made again, with a one-line
# notice. Only heals_dev, never a database DATABASE_URL names or another
# MIX_ENV's (tools/dev/intent_log_key.exs checks that too).
dev_db_ready() {
  mix ecto.create --quiet
  if [ -z "${DATABASE_URL:-}" ] && [ "${MIX_ENV:-dev}" = dev ]; then
    local rc=0
    mix run --no-start "$HEALS_DEV_DIR/intent_log_key.exs" || rc=$?
    if [ "$rc" = 3 ]; then
      echo "dev: heals_dev's intent log was written with the old published key: dropping and recreating the dev database" >&2
      mix ecto.drop --quiet --force-drop && mix ecto.create --quiet
    elif [ "$rc" != 0 ]; then
      return "$rc"
    fi
  fi
  mix ecto.migrate --quiet
}
# dev_database_url DB: the URL of a database in the dev Postgres.
dev_database_url() { echo "ecto://heals:${HEALS_DB_PASSWORD:?run dev_db_password first}@localhost:5433/$1"; }
