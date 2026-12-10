defmodule Afaik.V1.ProbeLink.Service do
  @moduledoc false

  use GRPC.Service, name: "afaik.v1.ProbeLink", protoc_gen_elixir_version: "0.17.1"

  rpc :Connect, stream(Afaik.V1.ProbeMessage), stream(Afaik.V1.HealerMessage)
end

defmodule Afaik.V1.ProbeLink.Stub do
  @moduledoc false

  use GRPC.Stub, service: Afaik.V1.ProbeLink.Service
end
