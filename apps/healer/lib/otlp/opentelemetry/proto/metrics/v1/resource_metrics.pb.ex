defmodule Opentelemetry.Proto.Metrics.V1.ResourceMetrics do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.metrics.v1.ResourceMetrics",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource, 1, type: Opentelemetry.Proto.Resource.V1.Resource

  field :scope_metrics, 2,
    repeated: true,
    type: Opentelemetry.Proto.Metrics.V1.ScopeMetrics,
    json_name: "scopeMetrics"

  field :schema_url, 3, type: :string, json_name: "schemaUrl"
end
