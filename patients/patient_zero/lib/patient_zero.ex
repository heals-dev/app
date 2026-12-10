defmodule PatientZero do
  @moduledoc """
  The heals playground patient. See `PatientZero.Faults` for the fault switches.
  """

  @doc "A quick look at the patient's vital signs, for IEx and tests."
  @spec status() :: map()
  def status do
    %{
      orders_running: Process.whereis(PatientZero.Orders.Supervisor) != nil,
      queue_depth: PatientZero.OrderQueue.depth(),
      dead_letters: length(PatientZero.OrderQueue.dead_letters()),
      sink_mailbox: PatientZero.EventSink.mailbox_len(),
      faults: PatientZero.Faults.active()
    }
  end
end
