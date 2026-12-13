#!/bin/sh
# The healer image's entrypoint (deploy/healer/Dockerfile).
#
#   start      migrate the database (unless HEALS_MIGRATE=0), then run the healer
#   migrate    only migrate
#   anything else is passed to bin/healer (rpc, remote, eval, version, ...)
set -eu
release=/app/bin/healer

case "${1:-start}" in
  start)
    if [ "${HEALS_MIGRATE:-1}" != 0 ]; then
      "$release" eval 'Healer.Release.migrate()'
    fi
    exec "$release" start
    ;;
  migrate)
    exec "$release" eval 'Healer.Release.migrate()'
    ;;
  *)
    exec "$release" "$@"
    ;;
esac
