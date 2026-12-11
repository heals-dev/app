defmodule Orders.Application do
  @moduledoc """
  The orders service: patient zero's order pipeline as the patient "orders".

      Orders.Supervisor
      ├── HealProbe                     mutual TLS to the healer; quarantine_message, restart_child
      ├── PatientZero.TaskSupervisor
      ├── PatientZero.OrderQueue        durable queue, outlives the workers
      ├── PatientZero.Orders.Supervisor
      │   └── PatientZero.Orders.Worker
      ├── PatientZero.EventSink
      ├── PatientZero.Traffic           background orders
      └── Orders.HTTP                   /healthz, /status, POST /fault/crash_loop, /fault/clear

  The crash loop: a poison order at the head of the queue crashes the worker
  until its supervisor gives up. The probe reports `supervisor_gave_up`; the
  healer's runbook quarantines the order and restarts the subtree.
  """
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {HealProbe,
       patient: "orders",
       healer: Application.get_env(:orders, :healer),
       tls: Application.get_env(:orders, :tls),
       healer_keys: Application.get_env(:orders, :healer_keys, []),
       remedies: [HealProbe.Remedy.RestartChild, PatientZero.Remedy.QuarantineMessage]},
      {Task.Supervisor, name: PatientZero.TaskSupervisor},
      PatientZero.OrderQueue,
      PatientZero.Orders.Supervisor,
      PatientZero.EventSink,
      PatientZero.Traffic,
      {Orders.HTTP, port: Application.get_env(:orders, :port, 8080)}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Orders.Supervisor)
  end
end
