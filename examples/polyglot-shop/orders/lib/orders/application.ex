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
      ├── PatientZero.Traffic           background orders (standalone only)
      ├── Orders.Checkout               the checkout hop: flow or standalone
      └── Orders.HTTP                   POST /orders, /healthz, /status, /fault/crash_loop, /fault/clear

  `POST /orders` puts the order through patient zero's pipeline (the queue
  and its worker), then the checkout hop (`Orders.Checkout`). With
  `CHECKOUT_URL` unset, orders runs standalone: patient zero's own background
  traffic, and a simulated checkout.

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
      {Orders.Checkout, Application.get_env(:orders, :checkout_url)},
      {Orders.HTTP, listen: Application.get_env(:orders, :listen, {{127, 0, 0, 1}, 8080})}
    ]

    # Standalone, patient zero's own background traffic keeps the pipeline busy.
    children =
      if Application.get_env(:orders, :checkout_url),
        do: children,
        else: children ++ [PatientZero.Traffic]

    Supervisor.start_link(children, strategy: :one_for_one, name: Orders.Supervisor)
  end
end
