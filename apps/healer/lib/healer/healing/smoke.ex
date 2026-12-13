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
      patient: triggered only by `operator:smoke`, executed by the patient's
      own probe, one step, `smoke_noop` (`HealProbe.Remedy.SmokeNoop`: level
      0, reversible, does nothing), which a probe offers only if its
      allow-list names it. A probe that doesn't has the treatment denied.
    * Verified as any treatment: healthy through the settle window (the
      patient's own failures count too), then kept.
  """

  alias Healer.Healing.Contract.Rule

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

  @doc "The built-in runbook of the smoke heal."
  @spec runbook() :: map()
  def runbook,
    do: %{
      name: "heals/smoke",
      patient: :any,
      kind: "telemetry",
      source: @source,
      executor: :patient,
      senders: [@sender],
      reason: "heals doctor --smoke: a no-op heal, end to end",
      steps: [%{remedy: "smoke_noop", params: %{}}]
    }
end
