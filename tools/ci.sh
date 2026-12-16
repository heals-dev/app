#!/usr/bin/env bash
# Runs the same checks as CI for every Mix project in the repo, or for the
# projects given as arguments: tools/ci.sh libs/heal_core
set -euo pipefail
source "$(dirname "$0")/dev/env.sh"
cd "$(dirname "$0")/.."

projects=("$@")
[ ${#projects[@]} -eq 0 ] && projects=(libs/heal_core libs/heal_probe libs/heal_protocol apps/healer apps/heals_cli patients/patient_zero protocol probes/heal_k8s)

for p in "${projects[@]}"; do
  echo "==> $p"
  if [ -f "$p/go.mod" ]; then
    (
      cd "$p"
      test -z "$(gofmt -l .)" || { gofmt -l .; echo "gofmt: files need formatting"; exit 1; }
      go vet ./...
      go test -race ./...
      # Known vulnerabilities in what we ship and test. Binary mode: the source
      # mode of govulncheck can't load Go 1.27 code yet.
      bins="$(mktemp -d)"
      trap 'rm -rf "$bins"' EXIT
      if [ -n "$(go list -f '{{if eq .Name "main"}}{{.ImportPath}}{{end}}' ./...)" ]; then go build -o "$bins/" ./...; fi
      go test -c -o "$bins/" ./... >/dev/null
      for b in "$bins"/*; do
        [ -f "$b" ] && ${GOVULNCHECK:-go run golang.org/x/vuln/cmd/govulncheck@v1.11.0} -mode=binary "$b"
      done
    )
    continue
  fi
  (
    cd "$p"
    mix deps.get --check-locked
    mix hex.audit
    mix deps.audit
    mix format --check-formatted
    mix compile --warnings-as-errors --force
    mix credo --strict
    # On GitHub, failing tests also go out as annotations: the run's log
    # needs a signed-in reader, annotations don't (they are public).
    log="$(mktemp)"
    set +e
    mix test --warnings-as-errors --cover 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    set -e
    if [ "$status" -ne 0 ]; then
      if [ "${GITHUB_ACTIONS:-}" = true ]; then
        grep -E -A20 '^ +[0-9]+\) test' "$log" | head -c 30000 \
          | awk 'BEGIN { ORS = "%0A" } { gsub(/%/, "%25"); gsub(/\r/, "%0D"); print }' \
          | sed 's/^/::error title=mix test failures in '"${p//\//-}"'::/'
        echo
      fi
      rm -f "$log"
      exit "$status"
    fi
    rm -f "$log"
  )
done

# The dev scripts' safety checks (loopback-only Erlang distribution, no SQL
# built from probe data), when the whole repo is checked.
if [ $# -eq 0 ]; then tools/dev/check-dev-scripts.sh; fi
