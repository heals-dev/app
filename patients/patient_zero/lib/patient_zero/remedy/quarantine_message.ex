defmodule PatientZero.Remedy.QuarantineMessage do
  @moduledoc """
  Moves the order at the head of the queue to the dead-letter list.
  Reversible: rollback puts the same order back at the head.
  """
  @behaviour HealCore.Remedy

  alias PatientZero.OrderQueue

  @impl true
  def describe do
    %{
      name: :quarantine_message,
      domain: :app,
      level: 2,
      reversibility: :reversible,
      blast_radius: :process,
      description: "Move the order at the head of the queue to the dead-letter list."
    }
  end

  @impl true
  def validate(params) when params == %{}, do: {:ok, %{}}
  def validate(params), do: {:error, {:invalid_params, params}}

  @impl true
  def apply(%{}), do: OrderQueue.quarantine_head()

  @impl true
  def rollback(order), do: OrderQueue.restore(order)
end
