defmodule HealAgents.Planner do
  @moduledoc """
  The Planner (`docs/25-agents.md`): from an incident, its diagnosis and the
  patient's catalogue, the smallest fix that treats the cause, or none.

  Checked here before anything leaves it, and by the gate again: every step
  names a remedy the catalogue lists, params are a JSON object, at most 3
  steps. A plan that fails a check is `valid: false` with the reason, and is
  never proposed. A plan never uses a containment remedy
  (`isolate_workload`, `deny_egress`, `quarantine_pod`): containment belongs
  to the security class and its runbooks, and text an attacker can write
  must not be able to ask for it. One model turn, plus one retry when the
  answer isn't JSON.
  """
  @behaviour HealAgents.Agent

  alias HealAgents.Agent
  alias HealAgents.{Prompt, Tools}

  @max_steps 3
  # Containment is the security class's (Healer.Healing.Security): its own
  # runbooks, its own rules. A plan never contains a workload, whatever the
  # text it read says.
  @containment ~w(isolate_workload deny_egress quarantine_pod)

  @impl true
  def name, do: "planner"

  @impl true
  def role, do: :plan

  @impl true
  def run(%{incident: incident, diagnosis: diagnosis} = input, ctx) do
    {mod, opts} = ctx.model

    catalogue =
      Map.get_lazy(input, :catalogue, fn -> Tools.Catalogue.catalogue(incident.patient) end)

    messages = [
      %{role: "system", content: Prompt.planner()},
      %{
        role: "user",
        content:
          "Plan a fix.\n" <>
            Prompt.data(
              "the incident",
              Tools.encode(Map.take(incident, [:patient, :kind, :source, :subject, :severity]))
            ) <>
            "\n" <>
            Prompt.data(
              "the diagnosis",
              Tools.encode(Map.take(diagnosis, [:root_cause, :tags, :confidence, :summary]))
            ) <>
            "\n" <> Prompt.data("the catalogue", Tools.encode(%{remedies: catalogue}))
      }
    ]

    ask(messages, mod, opts, catalogue, Agent.zero(), false)
  end

  defp ask(messages, mod, opts, catalogue, usage, retried?) do
    case mod.chat(messages, [], opts) do
      {:ok, reply} ->
        usage = Agent.add(usage, reply.usage)

        case Prompt.json(reply.text) do
          {:ok, plan} ->
            {:ok, check(plan, catalogue), usage}

          :error when not retried? ->
            more = [
              %{role: "assistant", content: reply.text || ""},
              %{role: "user", content: "Answer with the JSON object only, as specified."}
            ]

            ask(messages ++ more, mod, opts, catalogue, usage, true)

          :error ->
            {:error, :unparseable, usage}
        end

      {:error, why} ->
        {:error, why, usage}
    end
  end

  @doc false
  # The plan as proposed: steps as `%{remedy, params}`, `valid` and why not.
  def check(plan, catalogue) do
    offered = MapSet.new(catalogue, &to_string(&1.name))
    raw = List.wrap(plan["steps"])

    rationale =
      if is_binary(plan["rationale"]), do: Healer.LogText.cap(plan["rationale"], 600), else: ""

    steps =
      Enum.map(raw, fn
        %{"remedy" => r} = st when is_binary(r) -> %{remedy: r, params: st["params"]}
        other -> %{remedy: nil, params: other}
      end)

    why = problem(steps, offered)

    steps = Enum.map(steps, &%{&1 | params: &1.params || %{}})
    %{steps: steps, rationale: rationale, valid: why == nil, why: why}
  end

  # The first thing wrong with a plan, or nil.
  defp problem(steps, _offered) when length(steps) > @max_steps,
    do: "more than #{@max_steps} steps"

  defp problem(steps, offered) do
    Enum.find_value(steps, fn st ->
      cond do
        is_nil(st.remedy) ->
          "a step names no remedy"

        st.remedy not in offered ->
          "#{inspect(st.remedy)} is not in the catalogue"

        not is_map(st.params) and not is_nil(st.params) ->
          "params must be an object"

        st.remedy in @containment ->
          "#{st.remedy} is containment: only security runbooks contain a workload"

        true ->
          nil
      end
    end)
  end
end
