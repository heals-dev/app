#!/usr/bin/env bash
# Checks the dev scripts' safety properties (tools/dev/check-dev-scripts.sh):
#
#   1. every script parses (bash -n)
#   2. no distributed Erlang node with a cookie flag or on all interfaces:
#      no --cookie, no -setcookie, no --sname, and each --name node gets
#      $HEALS_DEV_DIST
#   3. healer.sh turns on neither an acting plaintext link nor tokenless
#      ingest unless asked, and makes an ingest token instead, and a random
#      intent log key; playground.sh
#      starts its healer with an ingest token and no plaintext link
#   4. playground.sh builds no SQL from shell values
#   5. a node started with $HEALS_DEV_DIST listens on 127.0.0.1 only, and
#      its cookie is not in its process arguments (needs elixir and lsof;
#      skipped without)
#   6. playground.sh's psql_q keeps hostile values data (needs the dev
#      Postgres, tools/dev/compose.yml; skipped without)
#   7. no script holds the dev Postgres's old fixed password; a fresh dev
#      Postgres gets a random one, in a 0600 file, and the dev healer a
#      random intent log key, in a 0600 file
set -euo pipefail
dev="$(cd "$(dirname "$0")" && pwd)"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { echo "ok:   $*"; }

for f in "$dev"/*.sh; do bash -n "$f" || bad "$f does not parse"; done
ok "scripts parse"

# A cookie given as a flag (or in ERL_AFLAGS) shows in `ps`.
if grep -nE -- '--cookie|--sname|setcookie|HEALS_DEV_COOKIE' "$dev"/*.sh | grep -v "^$dev/check-dev-scripts.sh:"; then
  bad "a node with a cookie flag or a short name"
fi
while IFS= read -r line; do
  case "$line" in *'ERL_AFLAGS="$HEALS_DEV_DIST"'*) ;; *) bad "node without HEALS_DEV_DIST: $line" ;; esac
done < <(grep -nE '(elixir|iex) .*--name ' "$dev"/*.sh | grep -v "^$dev/check-dev-scripts.sh:")
ok "distributed Erlang: loopback, and no cookie flag"

# healer.sh with stand-ins for docker and mix that print the environment.
stub="$(mktemp -d)"
keys_before="$(ls "$dev/keys/ingest.token" 2>/dev/null || true)"
log_key_before="$(ls "$dev/keys/intent_log.key" 2>/dev/null || true)"
trap 'rm -rf "$stub"' EXIT
printf '#!/bin/sh\nexit 0\n' >"$stub/docker"
printf '#!/bin/sh\n[ "$1" = run ] && env | grep -E "^HEALS_(INSECURE|INGEST|INTENT_LOG_KEY)" | sort\nexit 0\n' >"$stub/mix"
chmod +x "$stub/docker" "$stub/mix"
run_healer() { env -u HEALS_TLS_CERT -u HEALS_INTENT_LOG_KEY -u HEALS_INGEST_TOKEN -u HEALS_INGEST_TOKENS -u HEALS_INSECURE_LOOPBACK_ACT \
  -u HEALS_INGEST_INSECURE_LOOPBACK PATH="$stub:$PATH" bash "$dev/healer.sh" "$@" 2>/dev/null; }
out="$(run_healer)"
case "$out" in *INSECURE_LOOPBACK_ACT=1* | *INGEST_INSECURE_LOOPBACK=1*) bad "healer.sh opts in by default: $out" ;; esac
case "$out" in *HEALS_INGEST_TOKENS=payments=????????????????????????????????*) ;; *) bad "healer.sh made no ingest token" ;; esac
[ "$(stat -f %Lp "$dev/keys/ingest.token" 2>/dev/null || stat -c %a "$dev/keys/ingest.token")" = 600 ] || bad "ingest token file is not 0600"
out="$(run_healer --plaintext-act --tokenless-ingest)"
case "$out" in *INSECURE_LOOPBACK_ACT=1*INGEST_INSECURE_LOOPBACK=1* | *INGEST_INSECURE_LOOPBACK=1*INSECURE_LOOPBACK_ACT=1*) ;; *) bad "healer.sh opt-ins: $out" ;; esac
case "$out" in *HEALS_INTENT_LOG_KEY=????????????????????????????????????????????????????????????????*) ;; *) bad "healer.sh made no intent log key" ;; esac
[ -n "$keys_before" ] || rm -f "$dev/keys/ingest.token"
[ -n "$log_key_before" ] || rm -f "$dev/keys/intent_log.key"
ok "healer.sh: off unless asked; a random intent log key"

# playground.sh's healer: pods reach the host's loopback, so its ingest
# needs a token and its probe link TLS.
healer_env="$(sed -n '/^start_healer() {/,/^}/p' "$dev/playground.sh")"
case "$healer_env" in *'HEALS_INGEST_TOKEN="$(cat "$token_file")"'*) ;; *) bad "playground.sh starts its healer without an ingest token" ;; esac
case "$healer_env" in *'umask 077'*) ;; *) bad "playground.sh's ingest token file is not made 0600" ;; esac
if echo "$healer_env" | grep -vE '^[[:space:]]*#' | grep -nE 'HEALS_(INSECURE_LOOPBACK|INGEST_INSECURE_LOOPBACK)'; then
  bad "playground.sh opts its healer into plaintext"
fi
ok "playground.sh: ingest token, no plaintext"

# The dev Postgres password: never fixed in a script; random and 0600 when
# made (in a scratch copy of env.sh's keys directory).
if grep -nE 'heals-dev-only' "$dev"/*.sh "$dev/compose.yml" | grep -vE "^$dev/(check-dev-scripts|env)\.sh:"; then
  bad "a dev script or compose.yml holds the fixed Postgres password"
fi
scratch="$(mktemp -d)"
cp "$dev/env.sh" "$scratch/env.sh"
printf '#!/bin/sh\n[ "$1" = volume ] && exit 1\nexit 0\n' >"$stub/docker"
pw="$(env -u HEALS_DB_PASSWORD PATH="$stub:$PATH" bash -c "source '$scratch/env.sh' && dev_db_password && echo \$HEALS_DB_PASSWORD")"
case "$pw" in ????????????????????????????????????????????????) ;; *) bad "dev_db_password made no random password: $pw" ;; esac
[ "$(stat -f %Lp "$scratch/keys/postgres.password" 2>/dev/null || stat -c %a "$scratch/keys/postgres.password")" = 600 ] ||
  bad "the dev Postgres password file is not 0600"
key="$(env -u HEALS_DB_PASSWORD -u HEALS_INTENT_LOG_KEY PATH="$stub:$PATH" bash -c "source '$scratch/env.sh' && dev_db_password && echo \$HEALS_INTENT_LOG_KEY")"
case "$key" in ????????????????????????????????????????????????????????????????) ;; *) bad "dev_db_password made no random intent log key: $key" ;; esac
[ "$(stat -f %Lp "$scratch/keys/intent_log.key" 2>/dev/null || stat -c %a "$scratch/keys/intent_log.key")" = 600 ] ||
  bad "the dev intent log key file is not 0600"
rm -rf "$scratch"
ok "dev Postgres: random password, 0600; dev intent log key: random, 0600"

# Shell values inside SQL: '$x' or > $x in playground.sh.
if grep -nE "psql[^_].* -c |(select|where|from| and | or ).*('\\\$[A-Za-z_{]|[<>=] \\\$[A-Za-z_0-9{])" "$dev/playground.sh"; then
  bad "playground.sh builds SQL from shell values"
fi
ok "playground.sh: parameterised SQL"

if command -v lsof >/dev/null && (cd "$dev/../.." && mise exec -- elixir --version >/dev/null 2>&1); then
  # shellcheck source=/dev/null
  source "$dev/env.sh"
  listen="$(cd "$dev/../.." && ERL_AFLAGS="$HEALS_DEV_DIST" mise exec -- elixir --name "check_$$@127.0.0.1" -e \
    'System.cmd("lsof", ["-nP", "-a", "-p", System.pid(), "-iTCP", "-sTCP:LISTEN"]) |> elem(0) |> IO.write
     {args, 0} = System.cmd("ps", ["-o", "args=", "-p", System.pid()])
     cookie = Atom.to_string(Node.get_cookie())
     if String.contains?(args, cookie), do: IO.puts("COOKIE-IN-ARGS")')"
  case "$listen" in *COOKIE-IN-ARGS*) bad "a dev node's cookie is in its process arguments" ;; esac
  addrs="$(echo "$listen" | awk 'NR > 1 && $9 ~ /:/ {print $9}')"
  [ -n "$addrs" ] || bad "no distribution listener seen"
  for a in $addrs; do case "$a" in 127.0.0.1:*) ;; *) bad "node listens on $a" ;; esac; done
  ok "a dev node listens on loopback only ($addrs), its cookie not in its arguments"
else
  echo "skip: elixir or lsof missing"
fi

if docker exec heals-dev-postgres-1 true 2>/dev/null; then
  pg=heals-dev-postgres-1 db=heals_dev
  eval "$(sed -n '/^psql_q() {/,/^}/p;/^clean() /p;/^num() /p' "$dev/playground.sh")"
  evil=$'x\n1; select 1\' --'
  out="$(psql_q "select $(clean ":'v'"), :'n'::bigint + 1" v="$evil|y" n=41)"
  [ "$out" = "x 1; select 1' -- y|42" ] || bad "psql_q: [$out]"
  psql_q "select :'n'::bigint" n="1; select 2" >/dev/null && bad "psql_q took SQL as a number"
  [ "$(num '1; drop')" = 0 ] || bad "num"
  ok "psql_q: values stay data"
else
  echo "skip: no dev Postgres"
fi

[ "$fail" = 0 ] && echo "all dev script checks passed"
exit "$fail"
