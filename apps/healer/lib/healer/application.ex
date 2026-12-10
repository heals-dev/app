defmodule Healer.Application do
  @moduledoc """
  The healer's supervision tree (Phase 1):

      Healer.Supervisor
      ├── Healer.Repo                 incidents and signal events
      ├── Healer.SessionRegistry      connected probes, by patient (duplicate keys: replicas)
      ├── Healer.IncidentRegistry     open incident processes, by {patient, fingerprint}
      ├── Healer.IncidentSupervisor   one Healer.Incident.Case per open incident
      └── GRPC.Server.Supervisor      the ProbeLink endpoint (not started in tests)
  """
  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        Healer.Repo,
        {Registry, keys: :duplicate, name: Healer.SessionRegistry},
        {Registry, keys: :unique, name: Healer.IncidentRegistry},
        {DynamicSupervisor, name: Healer.IncidentSupervisor, strategy: :one_for_one}
      ] ++ probe_link()

    Supervisor.start_link(children, strategy: :one_for_one, name: Healer.Supervisor)
  end

  defp probe_link do
    cfg = Application.fetch_env!(:healer, :probe_link)

    if cfg[:start] do
      [
        {GRPC.Server.Supervisor,
         servers: [Healer.ProbeLink.Server],
         port: cfg[:port],
         start_server: true,
         adapter_opts: [ip: cfg[:ip]]}
      ]
    else
      []
    end
  end
end
