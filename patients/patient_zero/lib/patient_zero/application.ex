defmodule PatientZero.Application do
  @moduledoc """
  The patient's supervision tree:

      PatientZero.Supervisor
      ├── HealProbe                 allow-list, signals and vitals to the healer (dev)
      ├── PatientZero.TaskSupervisor
      ├── PatientZero.OrderQueue    durable queue, outlives the workers
      ├── PatientZero.Orders.Supervisor (transient)
      │   └── PatientZero.Orders.Worker
      ├── PatientZero.EventSink
      └── PatientZero.Traffic       background load (off in tests)

  `config :patient_zero, tls: [certfile:, keyfile:, cacertfile:]` links the
  probe to a real healer over mutual TLS (heals init's
  probes/patient-patient_zero.* and ca.crt). `config/runtime.exs` sets
  that, the healer, the patient's name and the pinned healer keys from
  `HEALS_HEALER`, `HEALS_PATIENT`, `HEALS_TLS_*` and `HEALS_HEALER_KEYS`.

  The order queue sits outside the orders subtree on purpose: a poison
  message survives restarts, as it would in a real broker, so OTP alone
  can't fix the crash loop.
  """
  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        {
          HealProbe,
          # Vital signs for the healer's health contract (charge latency and
          # errors, the event sink's mailbox), read every 5 s.
          patient: Application.get_env(:patient_zero, :patient, "patient_zero"),
          healer: Application.get_env(:patient_zero, :healer),
          insecure_loopback: Application.get_env(:patient_zero, :insecure_loopback, false),
          tls: Application.get_env(:patient_zero, :tls),
          healer_keys: healer_keys(),
          remedies: [
            HealProbe.Remedy.RestartChild,
            # Does nothing: heals doctor --smoke heals with it, end to end.
            HealProbe.Remedy.SmokeNoop,
            PatientZero.Remedy.QuarantineMessage,
            PatientZero.Remedy.OpenCircuit
          ],
          vitals: [
            %{
              name: "payments.charge",
              event: [:patient_zero, :payment, :charge],
              measurement: :duration,
              unit: :native,
              error: &PatientZero.Symptoms.payment_timed_out?/2
            },
            %{name: "mailbox.event_sink", mailbox: PatientZero.EventSink}
          ],
          telemetry: [
            %{
              event: [:patient_zero, :payment, :charge],
              when: &PatientZero.Symptoms.payment_timed_out?/2,
              severity: :warning
            }
          ]
        },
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

  # The healer's public signing key, pinned so its treatments can run here.
  # Dev: tools/dev/keys/healer.pub.json, written when the healer first starts.
  defp healer_keys do
    :patient_zero
    |> Application.get_env(:healer_keys, [])
    |> Enum.filter(&File.exists?/1)
  end
end
