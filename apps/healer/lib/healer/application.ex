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

  alias Healer.Healing.Signer
  alias Healer.Ingest.Transport
  alias Healer.ProbeLink.TLS

  @impl true
  def start(_type, _args) do
    :ok = check_otp(HealProtocol.Runtime.check(), System.get_env("HEALS_ALLOW_VULNERABLE_OTP"))
    :ok = Signer.load()
    :ok = check_step_timeout(Application.fetch_env!(:healer, :healing)[:step_timeout_ms])

    children =
      [
        Healer.Repo,
        Healer.Ingest.Throttle,
        {Registry, keys: :duplicate, name: Healer.SessionRegistry},
        {Registry, keys: :unique, name: Healer.IncidentRegistry},
        {Registry, keys: :unique, name: Healer.QueryRegistry},
        {DynamicSupervisor, name: Healer.IncidentSupervisor, strategy: :one_for_one},
        Healer.Healing.IntentLog,
        {Registry, keys: :unique, name: Healer.TreatmentRegistry},
        {DynamicSupervisor, name: Healer.ExecutorSupervisor, strategy: :one_for_one},
        Healer.Healing.Pending,
        Healer.Healing,
        # Closes incidents that went quiet while the healer was down; runs once.
        {Task, &__MODULE__.close_stale_on_start/0}
      ] ++ probe_link() ++ http_ingest()

    Supervisor.start_link(children, strategy: :one_for_one, name: Healer.Supervisor)
  end

  @doc false
  # The healer carries fixes and holds the signing keys: it refuses to run on an
  # OTP that lacks a known security fix, unless an operator overrides it.
  def check_otp(:ok, _override), do: :ok

  def check_otp({:vulnerable, version, floor}, "1") do
    require Logger

    Logger.error(
      "Running on Erlang/OTP #{version}, which lacks security fixes (need #{floor}); allowed by HEALS_ALLOW_VULNERABLE_OTP=1"
    )

    :ok
  end

  def check_otp({:vulnerable, version, floor}, _override) do
    raise "Erlang/OTP #{version} lacks security fixes: upgrade to #{floor} or later " <>
            "(or set HEALS_ALLOW_VULNERABLE_OTP=1 to run anyway)"
  end

  # Probes refuse a step valid for more than 300 s (HealProtocol admission), so
  # a longer step timeout would only produce steps that every probe refuses.
  @max_step_ms 300_000

  @doc false
  def check_step_timeout(ms) when is_integer(ms) and ms > 0 and ms <= @max_step_ms, do: :ok

  def check_step_timeout(ms) do
    raise "healing step_timeout_ms must be 1..#{@max_step_ms} (probes refuse longer steps), got #{inspect(ms)}"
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
      case Transport.bandit_opts(cfg) do
        {:ok, opts} -> [{Bandit, opts}]
        {:error, reason} -> raise ArgumentError, reason
      end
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
