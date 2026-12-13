defmodule Healer.Healing.Smoke do
  @moduledoc """
  The `heals doctor --smoke` heal: a real heal, end to end, that changes
  nothing (`Healer.Release.smoke_heal/1` runs it).

    * **The signal**: kind `telemetry`, source `heals/smoke`, from the
      principal `operator:smoke`. Only the healer itself sends it, from its
      release shell (`bin/healer rpc`, reachable only from inside the
      healer's host or container): no probe certificate, ingest token or
      loopback sender has that principal, and Triage refuses the source
      `heals/smoke` from any other (`:reserved_source`).
    * **The verdict**: every patient's contract has one more rule, `heals/smoke`
      (`rule/0`, shown in the evidence only when a smoke signal is in its
      window): a `heals/smoke` signal in the window makes the patient
      `:degraded`, so the policy gate considers the treatment. Nothing else
      sends that source, so the rule is healthy otherwise.
    * **The runbook**: `heals/smoke` (`runbook/0`), first among them, for any
      patient: triggered only by `operator:smoke`, one step, `smoke_noop`
      (`HealProbe.Remedy.SmokeNoop`: level 0, reversible, does nothing),
      which a probe offers only if its allow-list names it. A probe that
      doesn't has the treatment denied.
    * **The executor** (`executor/1`, the same rule for `heals doctor`'s
      check before the signal and for the runbook's plan): a linked probe
      of the patient that offers `smoke_noop`. The patient's own probe
      (`:patient`) if one does; else a multi-patient probe that serves the
      patient (its certificate's `probe:<id>`, allowed for the patient by
      `:multi_patient_probes` now, not only when it linked), such as
      heal-k8s (`"probe:k8s"`), named exactly as a runbook names it; the
      oldest such session first. A probe that doesn't serve the patient is
      never used.
    * Verified as any treatment: healthy through the settle window (the
      patient's own failures count too), then kept.
  """

  alias Healer.Healing.Contract.Rule
  alias Healer.Healing.Runbooks
  alias Healer.ProbeLink.Identity

  @sender "operator:smoke"
  @source "heals/smoke"

  @doc "The principal of the smoke signal; nothing but the healer has it."
  @spec sender() :: String.t()
  def sender, do: @sender

  @doc "The smoke signal's source (reserved, `Healer.Triage`)."
  @spec source() :: String.t()
  def source, do: @source

  @doc "The contract rule every patient has: a smoke signal makes it `:degraded`."
  @spec rule() :: Rule.t()
  def rule,
    do: %Rule{
      name: "heals/smoke",
      type: :count,
      kinds: ["telemetry"],
      source: @source,
      op: :>=,
      threshold: 1,
      builtin: true
    }

  @remedy "smoke_noop"

  @doc """
  Which linked probe of `patient` runs its smoke heal: `:patient` for its
  own probe, `"probe:<id>"` for a multi-patient probe that serves it, nil
  when no linked probe of it offers `smoke_noop` (see the moduledoc).
  """
  @spec executor(String.t()) :: Runbooks.principals() | nil
  def executor(patient) do
    offering =
      Healer.SessionRegistry
      |> Registry.lookup(patient)
      |> Enum.map(fn {_pid, meta} -> meta end)
      |> Enum.filter(&offers?/1)
      |> Enum.sort_by(&connected_at/1)

    cond do
      Enum.any?(offering, &Runbooks.allows?(:patient, &1[:principal], patient)) ->
        :patient

      probe = Enum.find(offering, &serves?(&1[:principal], patient)) ->
        probe[:principal]

      true ->
        nil
    end
  end

  defp offers?(meta), do: Enum.any?(meta[:remedies] || [], &(to_string(&1) == @remedy))

  defp serves?("probe:" <> id, patient) when id != "",
    do: Identity.allows?({:probe, id}, patient)

  defp serves?(_principal, _patient), do: false

  defp connected_at(%{connected_at: %DateTime{} = at}), do: DateTime.to_unix(at, :microsecond)
  defp connected_at(_meta), do: 0

  @doc """
  The built-in runbook of the smoke heal. Its `executor:` here is only the
  default: a plan of it takes `executor/1` of the incident's patient
  (`Healer.Healing.Runbooks`), falling back to `:patient` (and so a
  denied treatment) when no probe offers `smoke_noop`.
  """
  @spec runbook() :: map()
  def runbook,
    do: %{
      name: "heals/smoke",
      patient: :any,
      kind: "telemetry",
      source: @source,
      executor: :patient,
      smoke: true,
      senders: [@sender],
      reason: "heals doctor --smoke: a no-op heal, end to end",
      steps: [%{remedy: @remedy, params: %{}}]
    }
end
