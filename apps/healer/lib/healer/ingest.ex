defmodule Healer.Ingest do
  @moduledoc """
  Signals from outside the probe protocol: Alertmanager and OpenTelemetry
  (`Healer.Ingest.Router`). They go through the same triage as probe signals.
  """

  require Logger
  alias Healer.LogText

  @doc "Records signals; returns `{accepted, rejected}`. One failure never stops the rest."
  @spec record([HealCore.Signal.t()], String.t() | nil) ::
          {non_neg_integer(), non_neg_integer()}
  def record(signals, principal \\ nil) do
    Enum.reduce(signals, {0, 0}, fn signal, {ok, failed} ->
      case safe_ingest(signal, principal) do
        {:ok, _incident} ->
          {ok + 1, failed}

        {:error, reason} ->
          Logger.warning("ingest: signal rejected: #{LogText.quoted(reason)}")
          {ok, failed + 1}
      end
    end)
  end

  defp safe_ingest(signal, principal) do
    Healer.Triage.ingest(signal, principal)
  catch
    :exit, reason -> {:error, {:triage_failed, reason}}
  end
end
