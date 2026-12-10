defmodule HealProbe.Hooks do
  @moduledoc """
  Installs the logger handler and telemetry rules when the probe starts, and
  removes them when it stops, leaving the app's logging as it found it.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    patient = Keyword.fetch!(opts, :patient)
    {:ok, restore} = HealProbe.LoggerHandler.install(patient)
    telemetry = HealProbe.TelemetryRules.attach(Keyword.get(opts, :telemetry, []), patient)
    {:ok, %{restore: restore, telemetry: telemetry}}
  end

  @impl true
  def terminate(_reason, s) do
    HealProbe.TelemetryRules.detach(s.telemetry)
    HealProbe.LoggerHandler.uninstall(s.restore)
  end
end
