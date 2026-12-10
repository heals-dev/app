defmodule PatientZero.Symptoms do
  @moduledoc "Which telemetry events the probe reports as symptoms."

  @doc "A payment charge that timed out."
  @spec payment_timed_out?(map(), map()) :: boolean()
  def payment_timed_out?(_measurements, metadata), do: Map.get(metadata, :result) == :timeout
end
