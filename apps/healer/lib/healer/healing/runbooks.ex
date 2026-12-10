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
  """

  alias Healer.Incidents.Incident

  @type step :: %{remedy: String.t(), params: map()}
  @type plan :: %{name: String.t(), reason: String.t(), steps: [step()]}

  @spec match(Incident.t(), [map()]) :: {:ok, plan()} | :none
  def match(%Incident{} = incident, runbooks \\ Application.get_env(:healer, :runbooks, [])) do
    case Enum.find(runbooks, &matches?(&1, incident)) do
      nil ->
        :none

      rb ->
        {:ok,
         %{
           name: rb.name,
           reason: rb[:reason] || rb.name,
           steps: Enum.map(rb.steps, &%{remedy: &1.remedy, params: fill(&1.params, incident)})
         }}
    end
  end

  defp matches?(rb, i) do
    rb[:patient] in [:any, i.patient] and rb.kind == i.kind and
      rb[:source] in [nil, i.source] and rb[:subject] in [nil, i.subject]
  end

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
