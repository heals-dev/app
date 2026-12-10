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

echo "generated: protocol/gen/go and libs/heal_protocol/lib"
