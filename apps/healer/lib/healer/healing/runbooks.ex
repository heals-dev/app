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
      principals such as `"probe:k8s"` or `"ingest:shop-collector"`. The default is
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
  ## Contract breaches

  A runbook with `contract: "<rule>"` (instead of `kind:`, `source:` and
  `subject:`) treats a breach of that rule of the patient's health contract
  (`Healer.Healing.Contracts`), which `Healer.Healing.Contract.Watch`
  raises as a signal from the healer itself (`healer:contract`):

      %{
        name: "patient_zero/slow_payments",
        patient: "patient_zero",
        contract: "charge_latency",
        reason: "Charges are slow: open the circuit to the payment gateway.",
        steps: [%{remedy: "open_circuit", params: %{}}]
      }

  It matches only an incident with a recent breach signal, and only while
  the rule is breached counting the runbook's `senders` alone
  (`Healer.Healing.Health.breached?/3`): a principal the runbook leaves out
  can't trigger it by feeding the rule. The treatment is verified on the
  same senders and executor, and the breached rule must have readings in
  the settle window (`require:`), so it is kept only when the rule is seen
  to be healthy again.

  ## Runbooks in the database

  Besides the config runbooks, runbooks can live in the database
  (`Healer.Learning.Runbook`): learned ones, promoted by a human from a
  candidate (`Healer.Learning`). `all/0` gives the config runbooks first, in
  order, then the database ones; a database runbook whose name a config
  runbook has is ignored. A learned runbook matches its trigger exactly
  (`exact: true`: patient, kind, source and subject, a missing subject only
  an incident without one), and its params are used as stored, not filled.

  Every plan says who it came from (`origin`) and, for a database runbook, its
  `state` (`assist` or `auto`), which `Healer.Healing.Policy.tighten/2` reads.
  """

  alias Healer.Healing.Health
  alias Healer.Incidents.Incident
  alias Healer.Learning.Library

  @type step :: %{remedy: String.t(), params: map()}
  @type principals :: :patient | :probe | :ingest | String.t()
  @type plan :: %{
          name: String.t(),
          reason: String.t(),
          steps: [step()],
          executor: principals(),
          senders: [principals()],
          origin: String.t(),
          state: String.t() | nil
        }

  @doc """
  The first runbook that matches the incident, given the principals that sent
  its signals in the health window (`senders`).
  """
  @spec match(Incident.t(), [String.t()], [map()]) :: {:ok, plan()} | :none
  def match(%Incident{} = incident, senders, runbooks \\ all()) do
    case Enum.find(runbooks, &matches?(&1, incident, senders)) do
      nil ->
        :none

      rb ->
        {executor, steps} = plan_of(rb, incident)

        {:ok,
         %{
           name: rb.name,
           reason: rb[:reason] || rb.name,
           executor: executor,
           senders: senders(rb),
           origin: "runbook",
           state: rb[:state],
           steps: steps
         }}
    end
  end

  @doc """
  What a runbook would do for an incident, whatever sent its signals: its
  executor and its steps with params filled. An approval request compares
  this with its treatment's, so a changed runbook voids the request.
  """
  @spec plan_of(map(), Incident.t()) :: {principals(), [step()]}
  def plan_of(rb, %Incident{} = incident) do
    steps =
      Enum.map(rb.steps, fn st ->
        %{
          remedy: st.remedy,
          params: if(rb[:exact], do: st.params, else: fill(st.params, incident))
        }
      end)

    {executor(rb), steps}
  end

  @doc """
  Every runbook that may match: the config runbooks, in order, then the
  database ones (`Healer.Learning.Library.active/0`) whose name no config
  runbook has.
  """
  @spec all() :: [map()]
  def all do
    config = Application.get_env(:healer, :runbooks, [])
    names = MapSet.new(config, & &1.name)
    config ++ Enum.reject(Library.active(), &MapSet.member?(names, &1.name))
  end

  defp matches?(rb, i, senders) do
    case contract_rule(rb) do
      nil ->
        trigger?(rb, i) and
          Enum.any?(senders, fn sender ->
            Enum.any?(senders(rb), &allows?(&1, sender, i.patient))
          end)

      rule ->
        contract_trigger?(rb, rule, i) and Health.contract_sender() in senders and
          Health.breached?(i.patient, rule, senders(rb))
    end
  end

  @doc """
  The senders of each runbook that treats a breach of one of `patient`'s
  contract rules, by rule: `%{rule => [senders]}`. The contract watch
  evaluates each rule with these, so readings from a principal a runbook
  leaves out can't hide a breach that runbook would treat.
  """
  @spec contract_senders(String.t(), [map()]) :: %{String.t() => [[principals()]]}
  def contract_senders(patient, runbooks \\ all()) do
    for rb <- runbooks,
        rule = contract_rule(rb),
        rule != nil,
        contract_patient?(rb, patient),
        reduce: %{} do
      acc -> Map.update(acc, rule, [senders(rb)], &Enum.uniq([senders(rb) | &1]))
    end
  end

  # The contract rule a runbook treats: `contract:`, or (a learned runbook)
  # the trigger of a breach signal, kind vital and source contract/<rule>.
  defp contract_rule(%{contract: rule}) when is_binary(rule), do: rule
  defp contract_rule(%{kind: "vital", source: "contract/" <> rule}), do: rule
  defp contract_rule(_rb), do: nil

  defp contract_trigger?(rb, rule, i),
    do: contract_patient?(rb, i.patient) and i.kind == "vital" and i.source == "contract/" <> rule

  defp contract_patient?(rb, patient),
    do: if(rb[:exact], do: rb.patient == patient, else: rb[:patient] in [:any, patient])

  defp trigger?(%{exact: true} = rb, i),
    do:
      rb.patient == i.patient and rb.kind == i.kind and rb.source == i.source and
        rb.subject == i.subject

  defp trigger?(rb, i),
    do:
      rb[:patient] in [:any, i.patient] and rb.kind == i.kind and
        rb[:source] in [nil, i.source] and rb[:subject] in [nil, i.subject]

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
