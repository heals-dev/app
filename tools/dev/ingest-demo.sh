#!/usr/bin/env bash
# Sends what Alertmanager and an OpenTelemetry exporter would send to the local
# healer's HTTP ingest (tools/dev/healer.sh), then prints the open incidents.
# It sends the token healer.sh made for the run (tools/dev/keys/ingest.token),
# or HEALS_INGEST_TOKEN; none with tools/dev/healer.sh --tokenless-ingest.
# OTLP JSON is taken only from a token for one patient (healer.sh's token is
# for "payments") or tokenless loopback ingest.
set -euo pipefail
URL="http://127.0.0.1:${HEALS_INGEST_PORT:-7480}"
token_file="$(dirname "$0")/keys/ingest.token"
if [ -z "${HEALS_INGEST_TOKEN:-}" ] && [ -f "$token_file" ]; then
  HEALS_INGEST_TOKEN="$(cat "$token_file")"
fi
AUTH=()
[ -n "${HEALS_INGEST_TOKEN:-}" ] && AUTH=(-H "Authorization: Bearer $HEALS_INGEST_TOKEN")
now_ns="$(date +%s)000000000"
now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

post() { curl -sS ${AUTH[@]+"${AUTH[@]}"} -H 'content-type: application/json' -d "$2" "$URL$1"; echo; }

echo "Alertmanager: a firing alert for patient 'payments' (sent twice, as Alertmanager re-sends)"
alert='{"version":"4","status":"firing","alerts":[{"status":"firing","labels":{"alertname":"PaymentsErrorRateHigh","severity":"critical","heals_patient":"payments","service":"payments"},"annotations":{"summary":"5xx above 5% for 5 minutes"},"startsAt":"'"$now_iso"'","fingerprint":"9c1f2e3d4b5a6978"}]}'
post /ingest/alertmanager "$alert"
post /ingest/alertmanager "$alert"

echo "OTLP logs: an ERROR record from service 'payments'"
post /v1/logs '{"resourceLogs":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"payments"}}]},"scopeLogs":[{"logRecords":[{"timeUnixNano":"'"$now_ns"'","severityNumber":17,"severityText":"ERROR","body":{"stringValue":"provider timed out"},"attributes":[{"key":"exception.type","value":{"stringValue":"TimeoutError"}}]}]}]}]}'

echo "OTLP traces: an error span"
post /v1/traces '{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"payments"}}]},"scopeSpans":[{"spans":[{"name":"POST /charge","endTimeUnixNano":"'"$now_ns"'","status":{"code":2,"message":"upstream 504"}}]}]}]}'

echo "OTLP as protobuf (the exporter default) is refused with a hint:"
curl -sS ${AUTH[@]+"${AUTH[@]}"} -H 'content-type: application/x-protobuf' --data-binary $'\x0a\x00' -w ' (HTTP %{http_code})\n' "$URL/v1/logs"

docker exec heals-dev-postgres-1 psql -U heals -d heals_dev -c \
  "select kind, source, subject, severity, signal_count from incidents where status = 'open' and patient = 'payments' order by first_seen_at"
