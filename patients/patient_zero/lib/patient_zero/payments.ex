defmodule PatientZero.Gateway do
  @moduledoc """
  A fake external payment provider. Its latency is normally a few
  milliseconds; the `:slow_dependency` fault makes it take a second.
  """

  @spec charge(non_neg_integer()) :: {:ok, String.t()}
  def charge(amount) when is_integer(amount) and amount >= 0 do
    Process.sleep(PatientZero.Faults.gateway_latency_ms())
    {:ok, "ch_" <> Integer.to_string(System.unique_integer([:positive]))}
  end
end

defmodule PatientZero.Payments do
  @moduledoc """
  The patient's client for the payment gateway, with a timeout and a
  circuit breaker. With the circuit open (`open_circuit/1`, the
  `PatientZero.Remedy.OpenCircuit` remedy) a charge is queued for later
  settlement and the gateway isn't called.

  Emits `[:patient_zero, :payment, :charge]` with `%{duration: native_time}`
  and metadata `%{result: :ok | :timeout | :queued}`.
  """

  @timeout_ms 300

  @doc "Opens or closes the circuit to the gateway; returns whether it was open."
  @spec open_circuit(boolean()) :: boolean()
  def open_circuit(open?) when is_boolean(open?) do
    was = circuit_open?()
    :persistent_term.put({__MODULE__, :circuit_open}, open?)
    was
  end

  @spec circuit_open?() :: boolean()
  def circuit_open?, do: :persistent_term.get({__MODULE__, :circuit_open}, false)

  @spec charge(non_neg_integer()) :: {:ok, String.t()} | {:error, :timeout}
  def charge(amount) do
    started = System.monotonic_time()

    if circuit_open?() do
      :telemetry.execute(
        [:patient_zero, :payment, :charge],
        %{duration: System.monotonic_time() - started},
        %{result: :queued}
      )

      {:ok, "queued_" <> Integer.to_string(System.unique_integer([:positive]))}
    else
      gateway(amount, started)
    end
  end

  defp gateway(amount, started) do
    task =
      Task.Supervisor.async_nolink(PatientZero.TaskSupervisor, PatientZero.Gateway, :charge, [
        amount
      ])

    result =
      case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, charge_id}} -> {:ok, charge_id}
        _ -> {:error, :timeout}
      end

    :telemetry.execute(
      [:patient_zero, :payment, :charge],
      %{duration: System.monotonic_time() - started},
      %{result: if(match?({:ok, _}, result), do: :ok, else: :timeout)}
    )

    result
  end
end
