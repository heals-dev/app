# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Healer.Reporting.Mapper do
  @moduledoc """
  Turns the healer's own records (an incident, a treatment) into reporter
  records. Pure: no sending, no state.

  What goes in: kinds, states, verdicts, the runbook name, the heals version.
  What does not: the patient (a service name), the signal's subject, and
  anything from a signal's data. Those identify an install, so the reporter's
  strip step and detail levels see only what is listed here.
  """

  alias Reporter.Record

  @doc "The record for an incident event, at the time of the event."
  @spec incident(map(), atom(), DateTime.t()) :: Record.t()
  def incident(%{kind: kind, status: status, severity: severity}, event, at) do
    %Record{
      kind: :incident,
      at: at,
      stack: stack(),
      signal: "#{event} #{kind}",
      verdict: status,
      detail: severity && "severity #{severity}",
      recipe: nil,
      postmortem: nil,
      remedy: nil
    }
  end

  @doc "The record for a treatment that finished or ended, with its runbook and decision."
  @spec treatment(map(), DateTime.t()) :: Record.t()
  def treatment(%{state: state, runbook: runbook, decision: decision} = treatment, at) do
    %Record{
      kind: :treatment,
      at: at,
      stack: stack(),
      signal: "treatment #{state}",
      remedy: runbook,
      verdict: decision,
      recipe: runbook,
      postmortem: Map.get(treatment, :reason)
    }
  end

  defp stack do
    %{"heals" => to_string(Application.spec(:healer, :vsn) || "dev")}
  end
end
