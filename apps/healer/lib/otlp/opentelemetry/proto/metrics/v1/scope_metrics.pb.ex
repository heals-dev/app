defmodule Opentelemetry.Proto.Metrics.V1.ScopeMetrics do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.ScopeMetrics",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :scope, 1, type: Opentelemetry.Proto.Common.V1.InstrumentationScope
  field :metrics, 2, repeated: true, type: Opentelemetry.Proto.Metrics.V1.Metric
  field :schema_url, 3, type: :string, json_name: "schemaUrl"
end
