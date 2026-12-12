#!/usr/bin/env bash
# The heals polyglot playground: examples/polyglot-shop on a local kind
# cluster, healed live by a healer on this machine.
#
#   tools/dev/playground.sh up             build, create the cluster, deploy, wait until every probe is
#                                          linked and orders flow end to end
#   tools/dev/playground.sh fault <name>   break something; print the cascade, the root-cause heal,
#                                          the recovery, and the Scribe's incident reports
#   tools/dev/playground.sh watch          stream incident and treatment events and end-to-end numbers
#   tools/dev/playground.sh status         pods, probe sessions, each service's /status, end-to-end numbers
#   tools/dev/playground.sh tls            check the healer's TLS profile from this machine
#   tools/dev/playground.sh down           delete the cluster, stop the healer (and Postgres if up started it)
#
# The flow: loadgen -> orders (Elixir) -> checkout (Go) -> payments (Python),
# then notifications (Rust) for the confirmation. Faults (root service, heal):
#   gateway     checkout's gateway client fails       -> open_circuit (SDK)
#   poison      payments: poison message stalls charges -> quarantine_message (SDK)
#   bad_config  notifications: bad config push         -> revert_config (SDK)
#   crash_loop  orders: supervisor gives up            -> quarantine_message + restart_child (BEAM probe)
#   bad_deploy  checkout: a crashing new revision      -> rollback_rollout (heal-k8s)
#   clear       every fault switch off
# Services that suffer from another's fault report it as a dependency
# symptom (vital dependency_degraded <dependency>); no runbook treats those.
#
# What it runs: the healer from apps/healer (mise, mix) on 127.0.0.1:17443
# with mutual TLS and its own database (heals_playground) in the dev Postgres
# (tools/dev/compose.yml); a kind cluster "heals-playground" with its own
# kubeconfig (~/.kube/heals-playground; your kubectl context is untouched);
# the four services and heal-k8s in it, dialling the healer at
# host.docker.internal (Docker Desktop forwards it to this machine's loopback).
#
# The SDKs aren't published: their sources are copied from the sibling
# repositories (../sdk-go, ../sdk-py, ../sdk-rs next to this one; or
# HEALS_SDK_DIR, or HEALS_SDK_GO/_PY/_RS) into a staging build context, with
# the layout the services' go.mod replace and Cargo path dependency expect.
#
# DEV ONLY: dev certificates (tools/dev/certs.sh), the dev signing key.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
# dev_db_password and the dev intent-log key (tools/dev/env.sh). Its mix and
# iex wrappers are dropped: here the healer must run as a plain process
# (mise_env below puts mise's tools on PATH instead).
# shellcheck source=tools/dev/env.sh
source "$root/tools/dev/env.sh"
unset -f mix iex 2>/dev/null || true
shop="$root/examples/polyglot-shop"
cluster=heals-playground
export KUBECONFIG="${HEALS_PLAYGROUND_KUBECONFIG:-$HOME/.kube/heals-playground}"
state="${HEALS_PLAYGROUND_STATE:-$HOME/.cache/heals-playground}"
port="${HEALS_PLAYGROUND_PORT:-17443}"
ingest_port="${HEALS_PLAYGROUND_INGEST_PORT:-17480}"
db=heals_playground
pg=heals-dev-postgres-1
certs="$root/tools/dev/certs"
services=(checkout payments notifications orders)
sdk_dir="${HEALS_SDK_DIR:-$root/..}"
sdk_go="${HEALS_SDK_GO:-$sdk_dir/sdk-go}"
sdk_py="${HEALS_SDK_PY:-$sdk_dir/sdk-py}"
sdk_rs="${HEALS_SDK_RS:-$sdk_dir/sdk-rs}"
mkdir -p "$state"

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die() { printf 'playground: %s\n' "$*" >&2; exit 1; }
ts() { date -u +%H:%M:%S; }

need() {
  local missing=()
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  [ ${#missing[@]} -eq 0 ] || die "missing: ${missing[*]} (install them, then run again)"
}

# psql_q SQL [name=value ...]: runs SQL with psql variables. A value is
# only ever used as :'name' (a quoted literal, cast where a number is
# needed), never pasted into the SQL text: what the database returns (a
# probe's signal source or subject) and what the user types are data, not
# SQL. psql interpolates variables only in what it reads, so SQL goes in on
# stdin, not -c. Text columns are read through clean(), which turns control
# characters and the field separator into spaces, so one row is one line.
psql_q() {
  local sql="$1" vars=()
  shift
  for v in "$@"; do vars+=(-v "$v"); done
  docker exec -i "$pg" psql -U heals -d "$db" -X -q -At -F '|' -v ON_ERROR_STOP=1 ${vars[@]+"${vars[@]}"} 2>/dev/null <<<"$sql"
}
# clean(text) for psql_q's SQL.
clean() { echo "regexp_replace($1, '[[:cntrl:]|]', ' ', 'g')"; }
# A mark read back from the database: digits only, or 0.
num() { case "$1" in '' | *[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }

# mix and elixir from mise when they aren't on PATH (tools/dev/env.sh does
# the same with shell functions; the healer must run as a plain process here).
mise_env() {
  command -v mix >/dev/null 2>&1 && return 0
  command -v mise >/dev/null 2>&1 || die "mix not found: install mise and run 'mise install' in $root"
  eval "$(cd "$root" && mise env -s bash)"
}

healer_pid() {
  local pid
  pid="$(cat "$state/healer.pid" 2>/dev/null || true)"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && echo "$pid"
}

# ---------------------------------------------------------------- certificates

certificates() {
  say "certificates (tools/dev/certs.sh)"
  local missing=0
  for f in ca.crt probe-k8s.crt; do [ -f "$certs/$f" ] || missing=1; done
  for s in "${services[@]}"; do [ -f "$certs/patient-$s.crt" ] || missing=1; done
  if [ "$missing" = 1 ]; then
    "$root/tools/dev/certs.sh" "${services[@]}" >/dev/null
    rm -f "$certs/healer-playground.crt"
  fi
  # The healer's certificate as certs.sh makes it names localhost and
  # 127.0.0.1; pods reach it as host.docker.internal, so the playground
  # issues one more from the same dev CA with that name too.
  if [ ! -f "$certs/healer-playground.crt" ]; then
    (
      cd "$certs"
      if openssl pkey -in ca.key -noout -text 2>/dev/null | grep -q ML-DSA; then
        openssl genpkey -algorithm ML-DSA-87 -provparam ml-dsa.output_formats=seed-only -out healer-playground.key
        dgst=()
      else
        openssl ecparam -name secp384r1 -genkey -noout -out healer-playground.key
        dgst=(-sha384)
      fi
      openssl req -new -key healer-playground.key "${dgst[@]}" -subj "/CN=healer-playground" \
        -addext "subjectAltName=DNS:localhost,IP:127.0.0.1,DNS:host.docker.internal,URI:spiffe://heals.dev/healer" \
        -addext "extendedKeyUsage=serverAuth,clientAuth" -addext "keyUsage=critical,digitalSignature" \
        -out healer-playground.csr
      openssl x509 -req -in healer-playground.csr -CA ca.crt -CAkey ca.key -CAcreateserial "${dgst[@]}" \
        -days 90 -copy_extensions copy -out healer-playground.crt 2>/dev/null
      rm healer-playground.csr
      chmod 600 healer-playground.key
    )
  fi
  note "CA $certs/ca.crt; patients: ${services[*]}; heal-k8s: probe-k8s; healer: healer-playground"
}

# ---------------------------------------------------------------------- healer

start_healer() {
  say "healer on 127.0.0.1:$port (mutual TLS), database $db"
  if ! docker ps --format '{{.Names}}' | grep -qx "$pg"; then
    dev_db_up >/dev/null
    touch "$state/started-postgres"
    note "started the dev Postgres ($pg); down stops it again"
  fi
  if pid="$(healer_pid)"; then
    note "already running (pid $pid, log $state/healer.log)"
    return
  fi
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    die "port $port is taken by another process (HEALS_PLAYGROUND_PORT picks another)"
  fi
  mise_env
  export MIX_ENV=dev
  dev_db_password
  export DATABASE_URL="$(dev_database_url "$db")"
  (cd "$root/apps/healer" && mix deps.get >/dev/null 2>&1 && mix ecto.create --quiet && mix ecto.migrate --quiet)
  # The pods' connections reach this machine's loopback through Docker
  # Desktop, so whatever the healer serves on loopback is open to them. The
  # probe link: mutual TLS only, no HEALS_INSECURE_LOOPBACK. HTTP ingest is
  # plaintext on loopback, so it gets a random token for this run (mode
  # 0600 in $state/ingest.token): without one the dev healer would take any
  # patient's signals from any pod.
  local token_file="$state/ingest.token"
  (umask 077 && od -An -tx1 -N32 /dev/urandom | tr -d ' \n' >"$token_file.tmp" && mv "$token_file.tmp" "$token_file")
  (
    cd "$root/apps/healer"
    HEALS_TLS_CERT="$certs/healer-playground.crt" HEALS_TLS_KEY="$certs/healer-playground.key" \
      HEALS_TLS_CA="$certs/ca.crt" HEALS_PROBE_LINK_PORT="$port" HEALS_INGEST_PORT="$ingest_port" \
      HEALS_INGEST_TOKEN="$(cat "$token_file")" \
      HEALS_MULTI_PATIENT_PROBES="k8s:$(IFS=,; echo "${services[*]}")" \
      nohup mix run --no-start "$shop/healer/playground.exs" >"$state/healer.log" 2>&1 &
    echo $! >"$state/healer.pid"
  )
  for _ in $(seq 1 300); do
    grep -q "playground: healer up" "$state/healer.log" 2>/dev/null && break
    healer_pid >/dev/null || { tail -30 "$state/healer.log"; die "the healer did not start"; }
    sleep 0.5
  done
  grep -q "playground: healer up" "$state/healer.log" || die "the healer did not start in time ($state/healer.log)"
  [ -f "$root/tools/dev/keys/healer.pub.json" ] || die "no healer signing key in tools/dev/keys"
  note "pid $(healer_pid), log $state/healer.log"
  note "$(grep -o 'runbooks: .*' "$state/healer.log" | head -1)"
}

stop_healer() {
  local pid
  if pid="$(healer_pid)"; then
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
    kill -9 "$pid" 2>/dev/null || true
    note "healer stopped (pid $pid)"
  fi
  rm -f "$state/healer.pid"
}

# ---------------------------------------------------------------------- images

stage() {
  say "staging the build context ($state/context)"
  for d in "$sdk_go" "$sdk_py" "$sdk_rs"; do
    [ -d "$d" ] || die "SDK not found at $d: clone heals-dev/sdk-go, sdk-py and sdk-rs next to this repository, or set HEALS_SDK_DIR"
  done
  local ctx="$state/context"
  local ex=(--exclude .git --exclude _build --exclude deps --exclude target --exclude .venv
    --exclude __pycache__ --exclude .mypy_cache --exclude .ruff_cache --exclude .pytest_cache
    --exclude .elixir_ls --exclude cover --exclude .coverage)
  mkdir -p "$ctx/app/patients" "$ctx/app/probes" "$ctx/app/examples"
  rsync -a --delete "${ex[@]}" "$sdk_go/" "$ctx/sdk-go/"
  rsync -a --delete "${ex[@]}" "$sdk_py/" "$ctx/sdk-py/"
  rsync -a --delete "${ex[@]}" "$sdk_rs/" "$ctx/sdk-rs/"
  rsync -a --delete "${ex[@]}" "$root/libs/" "$ctx/app/libs/"
  rsync -a --delete "${ex[@]}" "$root/protocol/" "$ctx/app/protocol/"
  rsync -a --delete "${ex[@]}" "$root/patients/patient_zero/" "$ctx/app/patients/patient_zero/"
  rsync -a --delete "${ex[@]}" "$root/probes/heal_k8s/" "$ctx/app/probes/heal_k8s/"
  rsync -a --delete "${ex[@]}" "$shop/" "$ctx/app/examples/polyglot-shop/"
  note "sdk-go $(git -C "$sdk_go" rev-parse --short HEAD 2>/dev/null || echo '?'), sdk-py $(git -C "$sdk_py" rev-parse --short HEAD 2>/dev/null || echo '?'), sdk-rs $(git -C "$sdk_rs" rev-parse --short HEAD 2>/dev/null || echo '?') (working trees, uncommitted changes included)"
}

# Builds one image and tags it with its content id, so a changed image rolls
# its Deployment and an unchanged one leaves it alone.
build() { # name dockerfile
  local id
  docker build -q -f "$2" -t "heals-playground/$1:dev" "$state/context" >/dev/null || die "build of $1 failed"
  # The tag is a hash of the image's layers, which are content-addressed: the
  # image id itself changes with every build (provenance carries a time).
  id="$(docker image inspect -f '{{json .RootFS.Layers}}' "heals-playground/$1:dev" | shasum -a 256 | cut -c1-12)"
  docker tag "heals-playground/$1:dev" "heals-playground/$1:${id:0:12}"
  echo "${id:0:12}" >"$state/tag-$1"
  if ! docker exec "$cluster-control-plane" crictl images 2>/dev/null | grep -q "heals-playground/$1 *${id:0:12}"; then
    kind load docker-image "heals-playground/$1:${id:0:12}" --name "$cluster" >/dev/null 2>&1
  fi
  note "$1: heals-playground/$1:${id:0:12}"
}

images() {
  say "images (first build takes several minutes: Rust and the Elixir release)"
  for s in "${services[@]}"; do build "$s" "$state/context/app/examples/polyglot-shop/$s/Dockerfile"; done
  build heal-k8s "$state/context/app/examples/polyglot-shop/heal-k8s/Dockerfile"
  build loadgen "$state/context/app/examples/polyglot-shop/loadgen/Dockerfile"
}

# --------------------------------------------------------------------- cluster

create_cluster() {
  say "kind cluster $cluster (kubeconfig $KUBECONFIG)"
  if kind get clusters 2>/dev/null | grep -qx "$cluster"; then
    note "already there"
  else
    kind create cluster --name "$cluster" --kubeconfig "$KUBECONFIG" --wait 180s >/dev/null 2>&1 || die "kind create cluster failed"
    note "created"
  fi
}

tagged() { # manifest: the :dev tags replaced by the built ones
  local m
  m="$(cat "$1")"
  for s in "${services[@]}" heal-k8s loadgen; do
    m="${m//heals-playground\/$s:dev/heals-playground/$s:$(cat "$state/tag-$s")}"
  done
  printf '%s\n' "$m"
}

deploy() {
  say "deploying the shop and heal-k8s"
  kubectl apply -f "$shop/deploy/namespaces.yaml" >/dev/null
  local addr="host.docker.internal:$port"
  for ns in heals "${services[@]/#/shop-}"; do
    local who=probe-k8s
    [ "$ns" = heals ] || who="patient-${ns#shop-}"
    kubectl -n "$ns" create secret generic heals-probe --from-file=tls.crt="$certs/$who.crt" \
      --from-file=tls.key="$certs/$who.key" --from-file=ca.crt="$certs/ca.crt" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    kubectl -n "$ns" create configmap heals-healer --from-literal=address="$addr" \
      --from-file=healer.pub.json="$root/tools/dev/keys/healer.pub.json" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  done
  tagged "$shop/deploy/shop.yaml" | kubectl apply -f - >/dev/null
  tagged "$shop/deploy/heal-k8s.yaml" | kubectl apply -f - >/dev/null
  for s in "${services[@]}"; do kubectl -n "shop-$s" rollout status "deployment/$s" --timeout=180s >/dev/null; done
  kubectl -n heals rollout status deployment/heal-k8s --timeout=120s >/dev/null
  tagged "$shop/deploy/loadgen.yaml" | kubectl apply -f - >/dev/null
  kubectl -n shop-loadgen rollout status deployment/loadgen --timeout=120s >/dev/null
  kubectl get pods -A -l 'heals.dev/patient' -o wide --no-headers | awk '{printf "    %-20s %-32s %s\n", $1, $2, $4}'
  kubectl -n heals get pods --no-headers | awk '{printf "    %-20s %-32s %s\n", "heals", $1, $3}'
  kubectl -n shop-loadgen get pods --no-headers | awk '{printf "    %-20s %-32s %s\n", "shop-loadgen", $1, $3}'
}

# One line of end-to-end numbers from the load generator's /stats.
e2e() {
  kubectl get --raw /api/v1/namespaces/shop-loadgen/services/loadgen:http/proxy/stats 2>/dev/null |
    python3 -c '
import json, sys
try:
    w = json.load(sys.stdin)["window"]
except Exception:
    print("e2e: loadgen not answering")
    sys.exit()
hops = ", ".join("%s %d" % kv for kv in sorted(w["failed_by_hop"].items()))
print("e2e 10 s: %3d placed, %3d ok (%3.0f%%), %3d failed%s, %d confirmations pending, p50 %d ms, p95 %d ms" % (
    w["placed"], w["succeeded"], 100 * w["success_rate"], w["failed"],
    " (at " + hops + ")" if hops else "", w["confirmations_pending"], w["p50_ms"], w["p95_ms"]))'
}

# Waits until every service runs in flow mode and orders succeed end to end.
wait_flow() {
  say "waiting for the flow: loadgen -> orders -> checkout -> payments, notifications"
  local ok=""
  for _ in $(seq 1 90); do
    local st=""
    for s in "${services[@]}"; do st="$st $(svc_call GET "$s" /status 2>/dev/null)"; done
    if ! grep -q standalone <<<"$st" && [ "$(grep -o '"[a-z]*": *"flow"' <<<"$st" | wc -l)" -ge 5 ] &&
      e2e | grep -q '( *100%)'; then
      ok=1
      break
    fi
    sleep 2
  done
  [ -n "$ok" ] || die "the flow didn't come up: tools/dev/playground.sh status"
  note "every hop in flow mode"
  note "$(e2e)"
}

# The newest session of the patient's own probe (principal patient:<name>,
# proved by its certificate) that the healer log shows up and not yet down.
open_session() { # patient
  grep -hF "patient=\"$1\" principal=\"patient:$1\" " "$state/healer.log" 2>/dev/null | grep "playground: session " |
    awk '{ print substr($0, index($0, "playground: session ") + 20) }' |
    awk '$1 == "up" { up[$NF] = $0; order[++n] = $NF } $1 == "down" { delete up[$NF] }
      END { for (i = n; i > 0; i--) if (order[i] in up) { sub(/^up /, "", up[order[i]]); print up[order[i]]; exit } }'
}

wait_linked() {
  say "waiting for every service's probe to link over mutual TLS"
  for s in "${services[@]}"; do
    local line=""
    for _ in $(seq 1 120); do
      line="$(open_session "$s")"
      [ -n "$line" ] && break
      sleep 0.5
    done
    [ -n "$line" ] || die "$s did not link (kubectl -n shop-$s logs deploy/$s; $state/healer.log)"
    note "$line"
  done
  note "heal-k8s links for a patient on its first symptom (principal probe:k8s)"
}

# ---------------------------------------------------------------------- events

# Prints incidents and intent-log entries after the given marks; sets
# last_inc and last_seq. With a patient, only that patient's.
last_inc=0
last_seq=0
marks() {
  last_inc="$(psql_q "select coalesce(max(floor(extract(epoch from inserted_at)*1000000)),0)::bigint from incidents")"
  last_seq="$(psql_q "select coalesce(max(seq),0) from intent_log")"
  last_inc="$(num "$last_inc")"
  last_seq="$(num "$last_seq")"
}

events() { # [patient]
  local p="${1:-}"
  local rows
  rows="$(psql_q "select floor(extract(epoch from inserted_at)*1000000)::bigint, to_char(first_seen_at, 'HH24:MI:SS.MS'),
      $(clean patient), $(clean kind), $(clean source), $(clean "coalesce(subject, '')"), $(clean severity), substr(id::text, 1, 8)
    from incidents where floor(extract(epoch from inserted_at)*1000000) > :'last_inc'::bigint
      and (:'p' = '' or patient = :'p') order by inserted_at" last_inc="$last_inc" p="$p")"
  while IFS='|' read -r mark at patient kind source subject severity id; do
    [ -n "$mark" ] || continue
    printf '%s  %-13s incident %s opened: %s %s %s (%s)\n' "$at" "$patient" "$id" "$kind" "$source" "$subject" "$severity"
    last_inc="$(num "$mark")"
  done <<<"$rows"
  rows="$(psql_q "select l.seq, to_char(l.at, 'HH24:MI:SS.MS'), $(clean "coalesce(t.patient, '?')"), $(clean "coalesce(t.runbook, '')"), $(clean l.event),
      regexp_replace(
      case l.event
        when 'proposed' then 'decision ' || t.decision || coalesce(' (' || (l.data->>'why') || ')', '') || ', executor ' || coalesce(t.executor, '')
        when 'apply_intent' then 'step ' || coalesce(l.data->>'step', '?') || ' ' || coalesce(l.data->>'remedy', '') || ' ' || coalesce((l.data->'params')::text, '')
        when 'applied' then 'step ' || coalesce(l.data->>'step', '?') || ' in ' || coalesce(l.data->>'duration_ms', '?') || ' ms'
        when 'verifying' then 'grace ' || coalesce(l.data->>'grace_ms', '?') || ' ms, settle ' || coalesce(l.data->>'settle_ms', '?') || ' ms'
        when 'kept' then 'verdict ' || coalesce(l.data->>'verdict', '')
        else left(l.data::text, 120)
      end, '[[:cntrl:]|]', ' ', 'g')
    from intent_log l left join treatments t on t.id = l.treatment_id
    where l.seq > :'last_seq'::bigint and (:'p' = '' or t.patient = :'p') order by l.seq" last_seq="$last_seq" p="$p")"
  while IFS='|' read -r seq at patient runbook event detail; do
    [ -n "$seq" ] || continue
    printf '%s  %-13s %-15s %-34s %s\n' "$at" "$patient" "$event" "$runbook" "$detail"
    last_seq="$(num "$seq")"
    case "$event" in kept | rolled_back | interrupted | rollback_failed | undo_failed | not_healthy) last_terminal="$event" ;; esac
  done <<<"$rows"
}

watch_events() {
  say "incident and treatment events (times UTC; Ctrl-C to stop)"
  marks
  last_inc=0
  last_seq=0
  local last=0
  while true; do
    events
    if [ $((SECONDS - last)) -ge 5 ]; then
      printf '%s      %s\n' "$(ts)" "$(e2e)"
      last=$SECONDS
    fi
    sleep 1
  done
}

# ---------------------------------------------------------------------- faults

svc_call() { # method service path
  local path="/api/v1/namespaces/shop-$2/services/$2:http/proxy$3"
  if [ "$1" = POST ]; then
    kubectl create --raw "$path" -f /dev/null
  else
    kubectl get --raw "$path"
  fi
}

# The fault's incidents (opened since inc0), with their treatments.
summary() { # inc0
  psql_q "select substr(i.id::text, 1, 8), $(clean i.patient), $(clean "i.kind || ' ' || i.source || coalesce(' ' || i.subject, '')"),
      i.signal_count, i.status,
      $(clean "coalesce((select string_agg(t.runbook || ' ' || t.state, ', ') from treatments t where t.incident_id = i.id), 'none')")
    from incidents i where floor(extract(epoch from i.inserted_at)*1000000) > :'inc0'::bigint order by i.inserted_at" inc0="$(num "$1")"
}

open_since() { # inc0
  psql_q "select count(*) from incidents where status = 'open' and floor(extract(epoch from inserted_at)*1000000) > :'inc0'::bigint" inc0="$(num "$1")"
}

report() { # incident-id full|short (short: the header and the treatments)
  dev_db_password
  (cd "$root/apps/healer" && MIX_ENV=dev DATABASE_URL="$(dev_database_url "$db")" \
    mix healer.learning report "$1" 2>/dev/null) |
    if [ "$2" = full ]; then cat; else awk '/^## Timeline/ { skip = 1 } /^## Treatments/ { skip = 0 } /^## Similar/ { skip = 1 } !skip'; fi |
    grep -v '^$' | sed 's/^/    /'
}

fault() {
  local name="${1:-}" svc path
  case "$name" in
    gateway) svc=checkout path=/fault/gateway ;;
    poison) svc=payments path=/fault/poison ;;
    bad_config) svc=notifications path=/fault/bad_config ;;
    crash_loop) svc=orders path=/fault/crash_loop ;;
    bad_deploy) svc=checkout path="" ;;
    clear)
      for s in "${services[@]}"; do printf '    %-13s %s\n' "$s" "$(svc_call POST "$s" /fault/clear)"; done
      return
      ;;
    *) die "fault: gateway | poison | bad_config | crash_loop | bad_deploy | clear" ;;
  esac
  marks
  local inc0="$last_inc"
  say "$(ts) before"
  note "$(e2e)"
  say "$(ts) fault $name on $svc"
  if [ "$name" = bad_deploy ]; then
    note "before: $(kubectl -n shop-checkout get deploy checkout -o jsonpath='revision {.metadata.annotations.deployment\.kubernetes\.io/revision}, RELEASE={.spec.template.spec.containers[0].env[?(@.name=="RELEASE")].value}')"
    kubectl -n shop-checkout set env deployment/checkout FAULT=crash RELEASE=v2 >/dev/null
    note "deployed revision $(kubectl -n shop-checkout get deploy checkout -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}'): RELEASE=v2 FAULT=crash (panics 3 s after start)"
  else
    note "status: $(svc_call POST "$svc" "$path")"
  fi
  say "the cascade, the heal and the recovery (times UTC; e2e = the load generator's last 10 s)"
  local deadline=$((SECONDS + ${HEALS_PLAYGROUND_FOLLOW:-300})) last=0 every=2 phase=heal
  last_terminal=""
  while [ $SECONDS -lt $deadline ]; do
    events
    if [ "$phase" = heal ] && [ -n "$last_terminal" ]; then
      phase=recover
      every=5
      printf '%s      treatment %s; waiting for every incident to close (45 s without signals)\n' "$(ts)" "$last_terminal"
    fi
    if [ $((SECONDS - last)) -ge $every ]; then
      printf '%s      %s\n' "$(ts)" "$(e2e)"
      last=$SECONDS
    fi
    if [ "$phase" = recover ] && [ "$(open_since "$inc0")" = 0 ]; then
      printf '%s      every incident closed\n' "$(ts)"
      break
    fi
    sleep 1
  done
  say "$(ts) after"
  if [ "$name" = bad_deploy ]; then
    note "now: $(kubectl -n shop-checkout get deploy checkout -o jsonpath='revision {.metadata.annotations.deployment\.kubernetes\.io/revision}, RELEASE={.spec.template.spec.containers[0].env[?(@.name=="RELEASE")].value} FAULT={.spec.template.spec.containers[0].env[?(@.name=="FAULT")].value}')"
  fi
  note "$svc: $(svc_call GET "$svc" /status)"
  note "$(e2e)"
  say "incidents of this fault: who signalled what, and what treated it"
  printf '    %-8s  %-13s %-62s %7s  %-6s  %s\n' incident patient "kind source subject" signals status treatment
  local rows
  rows="$(summary "$inc0")"
  while IFS='|' read -r id patient what n status treated; do
    [ -n "$id" ] || continue
    printf '    %-8s  %-13s %-62s %7s  %-6s  %s\n' "$id" "$patient" "$what" "$n" "$status" "$treated"
  done <<<"$rows"
  if [ "${HEALS_PLAYGROUND_REPORTS:-1}" = 1 ]; then
    mise_env
    say "the Scribe's reports (mix healer.learning report)"
    local rows
    rows="$(psql_q "select i.id, (select count(*) from treatments t where t.incident_id = i.id) from incidents i
      where status = 'closed' and floor(extract(epoch from i.inserted_at)*1000000) > :'inc0'::bigint
      order by 2 desc, i.inserted_at" inc0="$(num "$inc0")")"
    while IFS='|' read -r id treated; do
      [ -n "$id" ] || continue
      echo
      if [ "$treated" -gt 0 ]; then report "$id" full; else report "$id" short; fi
    done <<<"$rows"
  fi
}

# ---------------------------------------------------------------- status, tls

status() {
  say "pods"
  kubectl get pods -A -l 'heals.dev/patient' --no-headers 2>/dev/null | awk '{printf "    %-20s %-32s %s %s\n", $1, $2, $3, $4}'
  kubectl -n heals get pods --no-headers 2>/dev/null | awk '{printf "    %-20s %-32s %s %s\n", "heals", $1, $2, $3}'
  say "healer"
  if pid="$(healer_pid)"; then note "running, pid $pid, log $state/healer.log"; else note "not running"; fi
  grep -h "playground: session" "$state/healer.log" 2>/dev/null | sed 's/.*playground: /    /' | tail -12
  say "services"
  for s in "${services[@]}"; do printf '    %-13s %s\n' "$s" "$(svc_call GET "$s" /status 2>/dev/null || echo unreachable)"; done
  say "end to end (loadgen)"
  note "$(e2e)"
  note "since start: $(kubectl get --raw /api/v1/namespaces/shop-loadgen/services/loadgen:http/proxy/stats 2>/dev/null |
    python3 -c 'import json, sys; print(json.dumps(json.load(sys.stdin)["total"], sort_keys=True))' 2>/dev/null || echo '?')"
}

tls_check() {
  say "the healer's TLS profile, probed with OpenSSL ($(openssl version | cut -d' ' -f1-2))"
  local c=(-connect "127.0.0.1:$port" -servername localhost -CAfile "$certs/ca.crt"
    -cert "$certs/patient-checkout.crt" -key "$certs/patient-checkout.key")
  local out
  out="$(openssl s_client "${c[@]}" -groups SecP384r1MLKEM1024 -brief </dev/null 2>&1 || true)"
  note "hybrid P-384 + ML-KEM-1024: $(echo "$out" | grep -E 'Protocol version|Negotiated TLS1.3 group|Ciphersuite' | sed 's/^ *//' | paste -sd ';' -)"
  out="$(openssl s_client "${c[@]}" -groups MLKEM1024 -brief </dev/null 2>&1 || true)"
  note "pure ML-KEM-1024:           $(echo "$out" | grep -E 'Negotiated TLS1.3 group' | sed 's/^ *//')"
  # P-384 alone is in the healer's profile on purpose (CNSA 1.0, for clients
  # without ML-KEM; libs/heal_protocol TLS); no heals probe or SDK offers it.
  if openssl s_client "${c[@]}" -groups P-384 -brief </dev/null >/dev/null 2>&1; then
    note "group P-384: accepted (the healer's CNSA 1.0 fallback; the probes offer only ML-KEM-1024 groups)"
  else
    note "group P-384: refused"
  fi
  for g in X25519 P-256 X25519MLKEM768; do
    if openssl s_client "${c[@]}" -groups "$g" -brief </dev/null >/dev/null 2>&1; then
      note "group $g: ACCEPTED (unexpected)"
    else
      note "group $g: refused"
    fi
  done
  if openssl s_client "${c[@]}" -tls1_2 -brief </dev/null >/dev/null 2>&1; then
    note "TLS 1.2: ACCEPTED (unexpected)"
  else
    note "TLS 1.2: refused"
  fi
  if curl -s -m 3 --http2-prior-knowledge "http://127.0.0.1:$port/" >/dev/null 2>&1; then
    note "plaintext HTTP/2: ANSWERED (unexpected)"
  else
    note "plaintext HTTP/2: no answer"
  fi
}

# ------------------------------------------------------------------------ main

cmd="${1:-}"
shift || true
case "$cmd" in
  up)
    need docker kind kubectl openssl rsync curl
    docker info >/dev/null 2>&1 || die "Docker isn't running"
    certificates
    start_healer
    create_cluster
    stage
    images
    deploy
    wait_linked
    wait_flow
    tls_check
    say "up. Try: tools/dev/playground.sh fault gateway   (or poison, bad_config, crash_loop, bad_deploy)"
    ;;
  fault) need kubectl docker; fault "$@" ;;
  watch) need docker; watch_events ;;
  status) need kubectl; status ;;
  tls) need openssl curl; tls_check ;;
  down)
    say "down"
    if command -v kind >/dev/null 2>&1 && kind get clusters 2>/dev/null | grep -qx "$cluster"; then
      kind delete cluster --name "$cluster" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1
      note "cluster $cluster deleted"
    fi
    stop_healer
    if [ -f "$state/started-postgres" ]; then
      docker compose -f "$root/tools/dev/compose.yml" stop >/dev/null
      rm -f "$state/started-postgres"
      note "dev Postgres stopped (its data is kept)"
    fi
    for s in "${services[@]}" heal-k8s loadgen; do
      docker images -q "heals-playground/$s" | sort -u | xargs docker rmi -f >/dev/null 2>&1 || true
    done
    note "images removed; the $db database is kept for inspection (drop it: docker exec $pg dropdb -U heals $db)"
    ;;
  *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
