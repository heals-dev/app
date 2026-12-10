defmodule HealProbe do
  @moduledoc """
  The thin probe that a patient application embeds.

  Add it to the patient's supervision tree with the remedies it allows:

      children = [
        {HealProbe, remedies: [HealProbe.Remedy.RestartChild, MyApp.Remedy.ToggleFlag]},
        # ...
      ]

  ## Phase 0 scope

  The probe holds the patient's **remedy allow-list** and can run those
  remedies locally. It has no network surface yet: the collector (signals
  out) and the transport to the healer (signed treatments in, over mTLS)
  arrive in later phases. See `docs/02-architecture.md` and
  `docs/09-security-model.md`.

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
