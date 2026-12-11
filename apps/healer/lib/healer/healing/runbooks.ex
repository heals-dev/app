defmodule Healer.Healing.Runbooks do
  @moduledoc """
  Runbooks turn an incident into a treatment, deterministically: no model,
  no guessing. Each is data (`config :healer, :runbooks`):

      %{
        name: "patient_zero/orders_gave_up",
        patient: "patient_zero",                 # or :any
        kind: "supervisor_gave_up",
        source: "Elixir.PatientZero.Orders.Supervisor",   # optional
        reason: "The orders supervisor gave up: quarantine the poison order, restart the subtree.",
        steps: [
          %{remedy: "quarantine_message", params: %{}},
          %{remedy: "restart_child",
            params: %{"supervisor" => "Elixir.PatientZero.Supervisor", "child" => "{{source}}"}}
        ]
      }

  Params may use `{{patient}}`, `{{kind}}`, `{{source}}` and `{{subject}}`
  from the incident. The first runbook that matches wins.

  ## Who carries it, and who may trigger it

  A remedy name is only what a probe declares in its Hello, so a runbook
  also says which kind of probe may run its treatment, by the principal its
  certificate proves (`Healer.ProbeLink.Session.principal/2`), never by what
  the Hello says:

    * `executor:` the probe that runs the steps. `:patient` (the default) is
      the patient's own probe, in-app or SDK, with a certificate for
      `spiffe://<domain>/patient/<patient>`; `:probe` is a multi-patient
      probe allowed to report for the patient, such as the heal-k8s operator
      (`spiffe://<domain>/probe/<id>`); `"probe:<id>"` is that one probe.
      The treatment binds only to a session of that kind.
    * `senders:` whose signals may trigger it: a list of `:patient`, `:probe`,
      `:ingest` (any HTTP ingest token or tokenless loopback ingest) or exact
      principals such as `"probe:k8s"` or `"ingest:token-1"`. The default is
      `[executor]`: the kind of probe that will act must itself have reported
      the failure. A runbook matches only an incident with a signal from one
      of them in the health window (`config :healer, :healing, window_ms:`),
      so a patient's own app can't make the operator roll back its
      deployment by reporting a crash for `deployment/<name>`. The same
      principals, with the executor, are the only ones whose failures count
      when the treatment is verified (`Healer.Healing.Health`), so a sender
      the runbook leaves out can't have a kept treatment undone either.

  A runbook that drives an infrastructure remedy (a rollout, a flag, a
  scale) names the exact principal of the operator that carries it, as
  executor and sender: `"probe:k8s"` for heal-k8s with a certificate for
  `spiffe://<domain>/probe/k8s`. `:probe` is any multi-patient probe the
  operator allows for the patient, so with it any of them could trigger the
  rollback with one report (skipping heal-k8s's own checks of the symptom),
  and the heal-k8s session would carry it out.

  A probe on a plaintext loopback link (`insecure_loopback`, development
  only) has no certificate: its principal is `loopback:<patient>`, and it
  counts as `:patient`, `:probe` and any exact `patient:` or `probe:`
  principal for its patient, as the Hello is all there is to go by.

      %{
        name: "checkout/crash_loop_after_deploy",
        patient: "checkout",
        kind: "crash",
        source: "deployment/checkout",
        executor: "probe:k8s",           # heal-k8s, by its certificate
        senders: ["probe:k8s"],          # its own reports only
        steps: [%{remedy: "rollback_rollout", params: %{"workload" => "{{source}}"}}]
      }
  """

  alias Healer.Incidents.Incident

  @type step :: %{remedy: String.t(), params: map()}
  @type principals :: :patient | :probe | :ingest | String.t()
  @type plan :: %{
          name: String.t(),
          reason: String.t(),
          steps: [step()],
          executor: principals(),
          senders: [principals()]
        }

  @doc """
  The first runbook that matches the incident, given the principals that sent
  its signals in the health window (`senders`).
  """
  @spec match(Incident.t(), [String.t()], [map()]) :: {:ok, plan()} | :none
  def match(
        %Incident{} = incident,
        senders,
        runbooks \\ Application.get_env(:healer, :runbooks, [])
      ) do
    case Enum.find(runbooks, &matches?(&1, incident, senders)) do
      nil ->
        :none

      rb ->
        {:ok,
         %{
           name: rb.name,
           reason: rb[:reason] || rb.name,
           executor: executor(rb),
           senders: senders(rb),
           steps: Enum.map(rb.steps, &%{remedy: &1.remedy, params: fill(&1.params, incident)})
         }}
    end
  end

  defp matches?(rb, i, senders) do
    rb[:patient] in [:any, i.patient] and rb.kind == i.kind and
      rb[:source] in [nil, i.source] and rb[:subject] in [nil, i.subject] and
      Enum.any?(senders, fn sender ->
        Enum.any?(senders(rb), &allows?(&1, sender, i.patient))
      end)
  end

  defp executor(rb), do: rb[:executor] || :patient
  defp senders(rb), do: rb[:senders] || [executor(rb)]

  @doc """
  Whose failures count when a treatment is verified: its runbook's senders
  (stored as `dump_executor/1` gives them; nil for a treatment from before
  they were stored) and its executor.
  """
  @spec verifiers([String.t()] | nil, String.t() | nil) :: [principals()]
  def verifiers(senders, executor),
    do: Enum.uniq(Enum.map(senders || [], &load_executor/1) ++ [load_executor(executor)])

  @doc """
  Whether `principal` is one of `who` (`:patient`, `:probe`, `:ingest` or an
  exact principal) for `patient`. Anything else allows no one.
  """
  @spec allows?(principals(), String.t() | nil, String.t()) :: boolean()
  def allows?(who, principal, patient)
  def allows?(_who, nil, _patient), do: false

  def allows?(who, "loopback:" <> p, patient) when who in [:patient, :probe], do: p == patient

  def allows?("probe:" <> id, "loopback:" <> p, patient) when id != "",
    do: p == patient

  def allows?("patient:" <> q, "loopback:" <> p, patient), do: q == patient and p == patient
  def allows?(:patient, principal, patient), do: principal == "patient:" <> patient
  def allows?(:probe, "probe:" <> id, _patient), do: id != ""
  def allows?(:ingest, "ingest:" <> id, _patient), do: id != ""
  def allows?(who, principal, _patient) when is_binary(who), do: who == principal
  def allows?(_who, _principal, _patient), do: false

  @doc "An executor (or a sender) as the treatment stores it, and back."
  @spec dump_executor(principals()) :: String.t()
  def dump_executor(who) when who in [:patient, :probe, :ingest], do: Atom.to_string(who)
  def dump_executor(who) when is_binary(who), do: who

  @spec load_executor(String.t() | nil) :: principals()
  def load_executor(nil), do: :patient

  def load_executor(who) when who in ["patient", "probe", "ingest"],
    do: String.to_existing_atom(who)

  def load_executor(who), do: who

  defp fill(%{} = params, i), do: Map.new(params, fn {k, v} -> {to_string(k), fill(v, i)} end)

  defp fill(v, i) when is_binary(v) do
    Enum.reduce(
      [patient: i.patient, kind: i.kind, source: i.source, subject: i.subject || ""],
      v,
      fn {k, val}, acc -> String.replace(acc, "{{#{k}}}", val) end
    )
  end

  defp fill(v, _i), do: v
end
