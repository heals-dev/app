defmodule Healer.Ingest do
  @moduledoc """
  Signals from outside the probe protocol: Alertmanager and OpenTelemetry
  (`Healer.Ingest.Router`). They go through the same triage as probe signals.
  """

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
          rejected(principal, reason)
          {ok, failed + 1}
      end
    end)
  end

  # Within the sender's log budget (Healer.Triage.warn/2).
  defp rejected(principal, reason),
    do:
      Healer.Triage.warn(principal || :ingest, fn ->
        "ingest: signal rejected: #{LogText.quoted(reason)}"
      end)

  defp safe_ingest(signal, principal) do
    Healer.Triage.ingest(signal, principal)
  catch
    :exit, reason -> {:error, {:triage_failed, reason}}
  end
end
