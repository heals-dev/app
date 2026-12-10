defmodule PatientZero.Application do
  @moduledoc """
  The patient's supervision tree:

      PatientZero.Supervisor
      ├── HealProbe                 allow-list + signals to the healer (dev)
      ├── PatientZero.TaskSupervisor
      ├── PatientZero.OrderQueue    durable queue, outlives the workers
      ├── PatientZero.Orders.Supervisor (transient)
      │   └── PatientZero.Orders.Worker
      ├── PatientZero.EventSink
      └── PatientZero.Traffic       background load (off in tests)

  The order queue sits outside the orders subtree on purpose: a poison
  message survives restarts, as it would in a real broker, so OTP alone
  can't fix the crash loop.
  """
  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        {HealProbe,
         patient: "patient_zero",
         healer: Application.get_env(:patient_zero, :healer),
         remedies: [HealProbe.Remedy.RestartChild, PatientZero.Remedy.QuarantineMessage],
         telemetry: [
           %{
             event: [:patient_zero, :payment, :charge],
             when: &PatientZero.Symptoms.payment_timed_out?/2,
             severity: :warning
           }
         ]},
        {Task.Supervisor, name: PatientZero.TaskSupervisor},
        PatientZero.OrderQueue,
        PatientZero.Orders.Supervisor,
        PatientZero.EventSink
      ] ++ traffic()

    Supervisor.start_link(children, strategy: :one_for_one, name: PatientZero.Supervisor)
  end

  defp traffic do
    if Application.get_env(:patient_zero, :traffic, false), do: [PatientZero.Traffic], else: []
  end
end
