#!/bin/sh
# The heals CLI in the healer image (deploy/healer/Dockerfile): the escript,
# run on the release's own ERTS.
#
# Erlang looks for modules in the current folder too: in a folder this user
# can't read (the image runs as uid 10001; a folder of the operator's is
# mounted), it crashes at boot or prints pages of code loader errors. Say
# what is wrong, once, before it starts.
if [ ! -r . ] || [ ! -x . ]; then
  echo "heals: can't read the current folder ${PWD:-.}: permission denied." \
    "Run the container as your own user: docker run --user \"\$(id -u):\$(id -g)\" ..." >&2
  exit 1
fi
for erts in /app/erts-*; do :; done
exec "$erts/bin/escript" /app/bin/heals.escript "$@"
