defmodule Opentelemetry.Proto.Trace.V1.ResourceSpans do
  @moduledoc false

  use Protobuf,
    full_name: "opentelemetry.proto.trace.v1.ResourceSpans",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource, 1, type: Opentelemetry.Proto.Resource.V1.Resource

  field :scope_spans, 2,
    repeated: true,
    type: Opentelemetry.Proto.Trace.V1.ScopeSpans,
    json_name: "scopeSpans"

  field :schema_url, 3, type: :string, json_name: "schemaUrl"
end
