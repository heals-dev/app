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
# started with "ERL_AFLAGS=$HEALS_DEV_DIST" listens on 127.0.0.1 only, with a
# cookie that is random for each run (HEALS_DEV_COOKIE to choose one). The
# cookie goes in the environment, not the command line, where `ps` would
# show it to other local users. An epmd already running keeps the address
# it was started with: stop it (`epmd -kill`) if `lsof -iTCP:4369` shows it
# on more than 127.0.0.1.
export ERL_EPMD_ADDRESS=127.0.0.1
HEALS_DEV_DIST="-setcookie ${HEALS_DEV_COOKIE:-$(dev_random_hex 32)} -kernel inet_dist_use_interface {127,0,0,1}"
