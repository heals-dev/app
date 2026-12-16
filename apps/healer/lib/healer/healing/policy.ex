defmodule Healer.Healing.Policy do
  @moduledoc """
  The policy gate (`docs/05-safety-and-guardrails.md`): may this treatment
  run now, and does it need a human? Pure, so every rule has a test.

  Checked in order; the first that applies decides:

  1. Healer kill switch on → the patient is treated as `observe`.
  2. No signing key → `deny :no_signing_key`.
  3. Verdict not `:degraded` → `deny :verdict_<verdict>` (never act on
     `:unknown`; nothing to heal when `:healthy`). Not for a security
     incident (`security?`, `Healer.Healing.Security`): a compromised
     workload usually looks healthy, and a person approves every such
     treatment anyway (`secure/2`).
  4. A step names a remedy no connected probe offers → `deny`.
  5. The patient is frozen for this executor (a rollback of its failed, or a
     treatment of it was interrupted) → `deny :frozen`.
  6. Budgets: too many treatments of the patient by this executor in the
     window → `deny :budget`; the same fingerprint treated again →
     `deny :flapping`. A security incident's treatment (`security?`) is
     never dropped by the first: past it, a decision that would run or wait
     for approval becomes `approve :budget`, so a person still sees it.
  7. Probes on a plaintext link (`insecure_loopback`, nothing proves who they
     are) and acting not allowed there → `suggest :plaintext_link`: a human
     decides, whatever the level.
  8. Autonomy, by the treatment's level (its highest step) and whether every
     step can be undone:

      | Mode | L0–L1 | L2 | L3 reversible | L3 irreversible | L4 |
      |------|-------|----|---------------|-----------------|----|
      | observe | auto | suggest | suggest | suggest | deny |
      | assist | auto | auto | approve | approve | approve |
      | autopilot | auto | auto | auto | approve | approve |

  The levels and reversibility come from the remedies' own descriptors (sent
  by the probe in Hello), never from a runbook's or an agent's claim.
  """

  @type decision :: :auto | :approve | :suggest | :deny
  @type mode :: :observe | :assist | :autopilot

  @spec decide([map()], map()) :: {decision(), atom() | String.t()}
  def decide(steps, ctx) do
    mode = if ctx.kill_switch?, do: :observe, else: ctx.mode
    descriptors = Enum.map(steps, &Map.get(ctx.descriptors, &1.remedy))

    with :ok <- guards(steps, descriptors, ctx) do
      decision =
        if Map.get(ctx, :plaintext_link?, false),
          do: {:suggest, :plaintext_link},
          else: autonomy(mode, level(descriptors), reversible?(descriptors))

      if security?(ctx) and over_budget?(ctx), do: to_people(decision), else: decision
    end
  end

  # A security treatment past the budget waits for a person, with the
  # budget as the reason: never on its own, never dropped.
  defp to_people({d, _why}) when d in [:auto, :approve], do: {:approve, :budget}
  defp to_people(decision), do: decision

  defp security?(ctx), do: Map.get(ctx, :security?, false) == true
  defp over_budget?(ctx), do: ctx.recent_for_patient >= ctx.limits.per_patient

  # The budget never drops a security treatment (rule 6).
  defp denied_by_budget?(ctx), do: over_budget?(ctx) and not security?(ctx)

  @doc """
  The kill switch and rules 2 to 6 again, for a treatment a human is about
  to approve: what the gate checked when it was proposed may no longer hold
  (the kill switch went on, the patient was frozen, its budget used up, it
  got healthy). While the kill switch is on nothing approved starts
  (`deny :kill_switch`). A security treatment a person approves is not
  held to the treatment budget (rule 6). `:ok`, or the denial.
  """
  @spec recheck([map()], map()) :: :ok | {:deny, atom() | String.t()}
  def recheck(_steps, %{kill_switch?: true}), do: {:deny, :kill_switch}

  def recheck(steps, ctx),
    do: guards(steps, Enum.map(steps, &Map.get(ctx.descriptors, &1.remedy)), ctx)

  # Rules 2 to 6: a denial, or :ok.
  defp guards(steps, descriptors, ctx) do
    cond do
      not ctx.signer_ready? ->
        {:deny, :no_signing_key}

      ctx.verdict != :degraded and not security?(ctx) ->
        {:deny, :"verdict_#{ctx.verdict}"}

      nil in descriptors ->
        {:deny, "remedy_not_offered:" <> missing(steps, ctx)}

      ctx.frozen? ->
        {:deny, :frozen}

      denied_by_budget?(ctx) ->
        {:deny, :budget}

      ctx.recent_for_fingerprint >= ctx.limits.per_fingerprint ->
        {:deny, :flapping}

      true ->
        :ok
    end
  end

  @doc """
  Tightens a decision for who proposed the treatment; it never loosens one.
  The gate's rules (`decide/2`) stay authoritative; this only turns `:auto`
  into `:approve`:

    * a treatment an agent proposed (`origin: "agent"`, Phase 3) waits for
      approval (`:agent_proposed`), as an operator's does;
    * a treatment a human proposed (`origin: "operator"`) waits for approval
      (`:operator_proposed`), as an agent's will;
    * a learned runbook in `assist` never runs without approval
      (`:learned_assist`);
    * a learned runbook in `auto` still needs approval for a treatment of
      level 3 or more, or with a step that can't be undone
      (`:learned_needs_approval`), whatever its record.

  `:approve`, `:suggest` and `:deny` pass through unchanged.
  """
  @spec tighten({decision(), atom() | String.t()}, map()) :: {decision(), atom() | String.t()}
  def tighten({:auto, _why}, %{origin: "operator"}), do: {:approve, :operator_proposed}
  def tighten({:auto, _why}, %{origin: "agent"}), do: {:approve, :agent_proposed}
  def tighten({:auto, _why}, %{state: "assist"}), do: {:approve, :learned_assist}

  def tighten({:auto, _why}, %{state: "auto", level: level, reversible?: rev})
      when level >= 3 or not rev,
      do: {:approve, :learned_needs_approval}

  def tighten(decision, _proposal), do: decision

  @doc """
  The security class (`Healer.Healing.Security`), last: a treatment of a
  security incident (`security?`) never runs without a person
  (`{:approve, :security}`), nor does any treatment of a patient frozen for
  auto-heal by one (`frozen?`, `{:approve, :security_freeze}`), whatever
  its level or the heal mode. It only turns `:auto` into `:approve`:
  `:suggest` already waits for people, and `:deny` stays.
  """
  @spec secure({decision(), atom() | String.t()}, %{security?: boolean(), frozen?: boolean()}) ::
          {decision(), atom() | String.t()}
  def secure({:auto, _why}, %{security?: true}), do: {:approve, :security}
  def secure({:auto, _why}, %{frozen?: true}), do: {:approve, :security_freeze}
  def secure(decision, _security), do: decision

  @doc "A treatment's level: its highest step."
  @spec level([map()]) :: 0..4
  def level(descriptors), do: descriptors |> Enum.map(& &1.level) |> Enum.max(fn -> 0 end)

  defp reversible?(descriptors), do: Enum.all?(descriptors, &(&1.reversibility != :forward_only))

  defp autonomy(_mode, level, _rev) when level <= 1, do: {:auto, :low_level}
  defp autonomy(:observe, 4, _rev), do: {:deny, :observe_mode}
  defp autonomy(:observe, _level, _rev), do: {:suggest, :observe_mode}
  defp autonomy(_mode, 2, _rev), do: {:auto, :level_2}
  defp autonomy(:autopilot, 3, true), do: {:auto, :autopilot_reversible}
  defp autonomy(_mode, _level, _rev), do: {:approve, :needs_approval}

  defp missing(steps, ctx),
    do:
      steps
      |> Enum.reject(&Map.has_key?(ctx.descriptors, &1.remedy))
      |> Enum.map_join(",", & &1.remedy)
end
