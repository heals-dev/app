#!/usr/bin/env bash
# Regenerates code from protocol/heals/v1/*.proto. Generated code is committed,
# so consumers don't need protoc. Needs: protoc, protoc-gen-go, protoc-gen-go-grpc,
# protoc-gen-elixir (mix escript.install hex protobuf).
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/go/bin:$HOME/.local/share/mise/installs/elixir/1.20.5-otp-28/.mix/escripts:$PATH"

rm -rf gen/go/heals ../libs/heal_protocol/lib/heals
mkdir -p gen/go ../libs/heal_protocol/lib

protoc -I . \
  --go_out=gen/go --go_opt=paths=source_relative \
  --go-grpc_out=gen/go --go-grpc_opt=paths=source_relative \
  heals/v1/probe.proto

protoc -I . \
  --elixir_out=plugins=grpc,one_file_per_module=true:../libs/heal_protocol/lib \
  heals/v1/probe.proto

# OTLP messages for the healer's OTLP/HTTP protobuf ingest (vendored, see
# third_party/opentelemetry-proto/README.md). Messages only: no gRPC services.
rm -rf ../apps/healer/lib/otlp && mkdir -p ../apps/healer/lib/otlp
(cd third_party/opentelemetry-proto && protoc -I . \
  --elixir_out=one_file_per_module=true:../../../apps/healer/lib/otlp \
  opentelemetry/proto/common/v1/common.proto \
  opentelemetry/proto/resource/v1/resource.proto \
  opentelemetry/proto/logs/v1/logs.proto \
  opentelemetry/proto/trace/v1/trace.proto \
  opentelemetry/proto/metrics/v1/metrics.proto \
  opentelemetry/proto/collector/logs/v1/logs_service.proto \
  opentelemetry/proto/collector/trace/v1/trace_service.proto \
  opentelemetry/proto/collector/metrics/v1/metrics_service.proto)

echo "generated: protocol/gen/go, libs/heal_protocol/lib and apps/healer/lib/otlp"
