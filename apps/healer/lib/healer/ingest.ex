defmodule Healer.Ingest do
  @moduledoc """
  Signals from outside the probe protocol: Alertmanager and OpenTelemetry
  (`Healer.Ingest.Router`). They go through the same triage as probe signals.
  """

  require Logger

  @doc "Records signals; returns `{accepted, rejected}`. One failure never stops the rest."
  @spec record([HealCore.Signal.t()]) :: {non_neg_integer(), non_neg_integer()}
  def record(signals) do
    Enum.reduce(signals, {0, 0}, fn signal, {ok, failed} ->
      case safe_ingest(signal) do
        {:ok, _incident} ->
          {ok + 1, failed}

        {:error, reason} ->
          Logger.warning("ingest: signal rejected: #{inspect(reason)}")
          {ok, failed + 1}
      end
    end)
  end

  defp safe_ingest(signal) do
    Healer.Triage.ingest(signal)
  catch
    :exit, reason -> {:error, {:triage_failed, reason}}
  end
end
