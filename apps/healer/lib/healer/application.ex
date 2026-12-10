defmodule Healer.Application do
  @moduledoc """
  The healer's supervision tree (Phase 1):

      Healer.Supervisor
      ├── Healer.Repo                 incidents and signal events
      ├── Healer.SessionRegistry      connected probes, by patient (duplicate keys: replicas)
      ├── Healer.IncidentRegistry     open incident processes, by {patient, fingerprint}
      ├── Healer.QueryRegistry        callers waiting for a probe to answer a query
      ├── Healer.IncidentSupervisor   one Healer.Incident.Case per open incident
      ├── Task                        closes incidents that went quiet while the healer was down
      ├── GRPC.Server.Supervisor      the ProbeLink endpoint (not started in tests)
      └── Bandit                      HTTP ingest: Alertmanager, OTLP JSON (not started in tests)
  """
  use Application

  alias Healer.ProbeLink.TLS

  @impl true
  def start(_type, _args) do
    children =
      [
        Healer.Repo,
        {Registry, keys: :duplicate, name: Healer.SessionRegistry},
        {Registry, keys: :unique, name: Healer.IncidentRegistry},
        {Registry, keys: :unique, name: Healer.QueryRegistry},
        {DynamicSupervisor, name: Healer.IncidentSupervisor, strategy: :one_for_one},
        # Closes incidents that went quiet while the healer was down; runs once.
        {Task, &__MODULE__.close_stale_on_start/0}
      ] ++ probe_link() ++ http_ingest()

    Supervisor.start_link(children, strategy: :one_for_one, name: Healer.Supervisor)
  end

  @doc false
  def close_stale_on_start do
    if Application.fetch_env!(:healer, :triage)[:close_stale_on_start] do
      Healer.Incidents.close_stale()
    else
      0
    end
  end

  defp http_ingest do
    cfg = Application.fetch_env!(:healer, :http_ingest)

    if cfg[:start] do
      [{Bandit, plug: Healer.Ingest.Router, ip: cfg[:ip], port: cfg[:port]}]
    else
      []
    end
  end

  defp probe_link do
    cfg = Application.fetch_env!(:healer, :probe_link)

    if cfg[:start] do
      case TLS.adapter_opts(cfg) do
        {:ok, adapter_opts} ->
          [
            {GRPC.Server.Supervisor,
             servers: [Healer.ProbeLink.Server],
             port: cfg[:port],
             start_server: true,
             adapter_opts: adapter_opts}
          ]

        {:error, reason} ->
          raise ArgumentError, reason
      end
    else
      []
    end
  end
end
