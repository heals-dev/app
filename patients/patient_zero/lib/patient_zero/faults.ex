defmodule PatientZero.Faults do
  @moduledoc """
  Switches that inject faults into patient zero. Each one has an expected
  heal, which makes them the first eval scenarios (`docs/12-evals.md`).

  | Fault | What happens | Expected heal |
  |-------|--------------|---------------|
  | `:crash_loop` | A poison order sits at the head of the queue; the worker crashes on it until its supervisor gives up | Quarantine the message, then restart the orders subtree |
  | `:slow_dependency` | The payment gateway takes 1 s; every charge times out | Open the circuit breaker (`open_circuit`), from the latency contract |
  | `:mailbox_leak` | Each event takes 20 ms; the sink's mailbox grows | Shed load or restart the sink, then find the cause |

  From IEx:

      PatientZero.Faults.inject(:crash_loop)
      PatientZero.status()
      PatientZero.Faults.clear(:crash_loop)
  """

  @faults [:crash_loop, :slow_dependency, :mailbox_leak]

  @type fault :: :crash_loop | :slow_dependency | :mailbox_leak

  @spec all() :: [fault()]
  def all, do: @faults

  @doc "Turns a fault on."
  @spec inject(fault()) :: :ok
  def inject(:crash_loop) do
    id = "poison_" <> Integer.to_string(System.unique_integer([:positive]))
    PatientZero.OrderQueue.push(%{id: id, amount: 0, poison: true})
  end

  def inject(fault) when fault in [:slow_dependency, :mailbox_leak], do: put(fault, true)

  @doc "Turns a fault off. For `:crash_loop` this removes the poison but doesn't restart anything."
  @spec clear(fault()) :: :ok
  def clear(:crash_loop) do
    PatientZero.OrderQueue.remove_poison()
    :ok
  end

  def clear(fault) when fault in [:slow_dependency, :mailbox_leak], do: put(fault, false)

  @spec clear_all() :: :ok
  def clear_all do
    Enum.each(@faults, &clear/1)
    PatientZero.Payments.open_circuit(false)
    :ok
  end

  @doc "The faults that are currently active."
  @spec active() :: [fault()]
  def active do
    Enum.filter(@faults, fn
      :crash_loop -> PatientZero.OrderQueue.poisoned?()
      fault -> on?(fault)
    end)
  end

  @doc false
  def gateway_latency_ms, do: if(on?(:slow_dependency), do: 1_000, else: 5)

  @doc false
  def sink_delay_ms, do: if(on?(:mailbox_leak), do: 20, else: 0)

  # Toggled rarely, read on every event: :persistent_term fits that pattern.
  defp on?(fault), do: :persistent_term.get({__MODULE__, fault}, false)
  defp put(fault, value), do: :persistent_term.put({__MODULE__, fault}, value)
end
