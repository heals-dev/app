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
    * `:telemetry`: telemetry rules, see `HealProbe.TelemetryRules`.
    * `:max_buffer`, `:batch_size`, `:flush_ms`: collector tuning.

  The probe dials out; the app opens no port. Links use mutual TLS when `:tls`
  is given; signed treatments come next. Treatments are not
  accepted from the healer yet: remedies only run through `run/2`.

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
end
