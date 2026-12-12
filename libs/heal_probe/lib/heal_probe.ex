defmodule HealProbe do
  @moduledoc """
  The thin probe that a patient application embeds.

  Add it to the patient's supervision tree with the remedies it allows:

      children = [
        {HealProbe, remedies: [HealProbe.Remedy.RestartChild, MyApp.Remedy.ToggleFlag]},
        # ...
      ]

  ## Options

    * `:remedies`: the remedy modules this patient allows.
    * `:patient`: the patient's name. With it, the probe collects signals:
      crashes and supervisors giving up (from OTP reports), plus any
      `:telemetry` rules (`HealProbe.TelemetryRules`).
    * `:healer`: `"host:port"` of the healer. With it, signals stream there
      (`HealProbe.Link`). Without it they are collected and discarded.
    * `:tls`: `[certfile:, keyfile:, cacertfile:]` for mutual TLS with the
      healer. The certificate must name this patient
      (`spiffe://heals.dev/patient/<name>`).
    * `:insecure_loopback`: `true` to allow a plaintext link to a loopback
      healer, for local development only. Without `:tls` and without it the
      link refuses to start: nothing would prove the healer is the healer.
    * `:telemetry`: telemetry rules, see `HealProbe.TelemetryRules`.
    * `:vitals`: vital signs for the healer's health contracts (telemetry
      events summarised, polled numbers, mailbox lengths), and `:vitals_ms`,
      how often they are read (default 5 s); see `HealProbe.Vitals`.
    * `:healer_keys`: paths of the healer's public signing keys to pin
      (`HealProtocol.Keys`). Without them no treatment from the healer runs.
    * `:kill_switch`: start with treatments refused (default `false`);
      flip it at runtime with `HealProbe.kill_switch/1`. A switch turned on
      at runtime stays on across probe restarts; `false` here doesn't undo it.
    * `:max_treatments_per_minute`: local rate limit (default 6).
    * `:max_buffer`, `:max_buffer_bytes`, `:batch_size`, `:flush_ms`,
      `:fingerprint_limit`, `:fingerprint_window_ms`: collector tuning
      (`HealProbe.Collector`; one problem's fingerprint adds at most 10
      signals a second by default).
    * `:max_pending`, `:max_pending_bytes`: unacknowledged batches the link
      keeps (`HealProbe.Link`).

  The probe dials out; the app opens no port. Links use mutual TLS when `:tls`
  is given. Treatments from the healer run only after the admission checks
  (`HealProbe.Executor`): a valid signature from a pinned key, this patient,
  fresh, not replayed, a registered remedy, kill switch off, within the rate
  limit, and the remedy's own validation.

  The probe must stay safe to ship in production: no LLM, no dynamic code,
  and nothing runs here that the patient did not register.
  """

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {HealProbe.Supervisor, :start_link, [opts]}, type: :supervisor}
  end

  @doc "The descriptors of the remedies this patient allows."
  defdelegate remedies(), to: HealProbe.Remedies, as: :list

  @doc "Validates and applies a registered remedy. Returns an undo token."
  defdelegate run(name, params \\ %{}), to: HealProbe.Remedies

  @doc "Undoes a remedy using the token that `run/2` returned."
  defdelegate rollback(token), to: HealProbe.Remedies

  @doc "The local kill switch: with it on, no treatment from the healer runs."
  defdelegate kill_switch(on?), to: HealProbe.Executor
end
