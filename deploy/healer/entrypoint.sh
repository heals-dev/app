#!/bin/sh
# The healer image's entrypoint (deploy/healer/Dockerfile).
#
#   start      migrate the database (unless HEALS_MIGRATE=0), add the approvers of
#              HEALS_APPROVERS_FILE it doesn't have yet (heals init's
#              approvers.json), then run the healer
#   migrate    only migrate
#   heals ...  the heals CLI (heals init, heals doctor, ...)
#   anything else is passed to bin/healer (rpc, remote, eval, version, ...)
set -eu
release=/app/bin/healer

case "${1:-start}" in
  start)
    if [ "${HEALS_MIGRATE:-1}" != 0 ]; then
      "$release" eval 'Healer.Release.migrate()'
    fi
    if [ -n "${HEALS_APPROVERS_FILE:-}" ]; then
      "$release" eval 'Healer.Release.seed_approvers()'
    fi
    exec "$release" start
    ;;
  heals)
    shift
    exec /usr/local/bin/heals "$@"
    ;;
  migrate)
    exec "$release" eval 'Healer.Release.migrate()'
    ;;
  *)
    exec "$release" "$@"
    ;;
esac
