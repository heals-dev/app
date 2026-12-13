#!/bin/sh
# The heals CLI in the healer image (deploy/healer/Dockerfile): the escript,
# run on the release's own ERTS.
for erts in /app/erts-*; do :; done
exec "$erts/bin/escript" /app/bin/heals.escript "$@"
