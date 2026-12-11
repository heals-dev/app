defmodule PatientZero.Remedy.OpenCircuit do
  @moduledoc """
  Opens the circuit breaker to the payment gateway: charges are queued for
  later settlement instead of waiting on a gateway that is too slow
  (`PatientZero.Faults` `:slow_dependency`). Reversible: rollback puts the
  breaker back as it was.
  """
  @behaviour HealCore.Remedy

  alias PatientZero.Payments

  @impl true
  def describe do
    %{
      name: :open_circuit,
      domain: :app,
      level: 2,
      reversibility: :reversible,
      blast_radius: :process,
      description: "Queue charges for later instead of calling the payment gateway."
    }
  end

  @impl true
  def validate(params) when params == %{}, do: {:ok, %{}}
  def validate(params), do: {:error, {:invalid_params, params}}

  @impl true
  def apply(%{}), do: {:ok, Payments.open_circuit(true)}

  @impl true
  def rollback(was_open) when is_boolean(was_open) do
    Payments.open_circuit(was_open)
    :ok
  end
end
