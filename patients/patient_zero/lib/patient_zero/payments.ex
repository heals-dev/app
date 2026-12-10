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
  The patient's client for the payment gateway, with a timeout.

  Emits `[:patient_zero, :payment, :charge]` with `%{duration: native_time}`
  and metadata `%{result: :ok | :timeout}`.
  """

  @timeout_ms 300

  @spec charge(non_neg_integer()) :: {:ok, String.t()} | {:error, :timeout}
  def charge(amount) do
    started = System.monotonic_time()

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
