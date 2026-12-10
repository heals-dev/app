defmodule Healer.Triage do
  @moduledoc """
  Routes each signal to the open incident with the same patient and
  fingerprint, starting one if needed. The fingerprint is always recomputed
  here; a probe's own fingerprint is never trusted.
  """

  alias HealCore.Signal
  alias Healer.Incident.Case

  @attempts 3

  @doc """
  Records a signal against its incident. Returns the incident id.

  If the incident's process is gone when the signal arrives (it crashed and
  is restarting, or it just closed), the registry can still point at it for
  a moment. Triage then looks again and retries, up to #{@attempts} times.
  """
  @spec ingest(Signal.t()) :: {:ok, Ecto.UUID.t()} | {:error, term()}
  def ingest(%Signal{} = signal) do
    key = {to_string(signal.patient), Signal.fingerprint(signal)}
    ingest(key, signal, @attempts)
  end

  defp ingest(_key, _signal, 0), do: {:error, :incident_unavailable}

  defp ingest(key, signal, attempts) do
    with {:ok, pid} <- incident_for(key, signal) do
      try do
        Case.record(pid, signal)
      catch
        :exit, {reason, _} = exit ->
          if gone?(reason) do
            Process.sleep(5)
            ingest(key, signal, attempts - 1)
          else
            exit(exit)
          end
      end
    end
  end

  # The process ended between the registry lookup and the call.
  defp gone?(reason) when reason in [:noproc, :normal, :shutdown], do: true
  defp gone?({:shutdown, _}), do: true
  defp gone?(_), do: false

  defp incident_for(key, signal) do
    case Registry.lookup(Healer.IncidentRegistry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(Healer.IncidentSupervisor, {Case, {key, signal}}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end
    end
  end
end
