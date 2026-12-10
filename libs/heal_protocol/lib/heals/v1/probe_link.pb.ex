defmodule Heals.V1.ProbeLink.Service do
  @moduledoc false

  use GRPC.Service, name: "heals.v1.ProbeLink", protoc_gen_elixir_version: "0.17.1"

  rpc :Connect, stream(Heals.V1.ProbeMessage), stream(Heals.V1.HealerMessage)
end

defmodule Heals.V1.ProbeLink.Stub do
  @moduledoc false

  use GRPC.Stub, service: Heals.V1.ProbeLink.Service
end
