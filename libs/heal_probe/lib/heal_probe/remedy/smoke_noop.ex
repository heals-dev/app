defmodule HealProbe.Remedy.SmokeNoop do
  @moduledoc """
  A remedy that does nothing, for `heals doctor --smoke`: a real heal, end
  to end (signal, incident, treatment, a signed step applied by this probe,
  verified, kept), that changes nothing in the patient.

  Opt-in: a probe offers it only when its allow-list names it
  (`remedies: [HealProbe.Remedy.SmokeNoop, ...]`). Level 0, reversible, its
  undo does nothing too. It takes no params, and its only effect is a log
  line. The healer proposes it only through its built-in `heals/smoke`
  runbook, which only the healer's own smoke signal (sent from its release
  shell, `Healer.Release.smoke_heal/1`) triggers.
  """
  @behaviour HealCore.Remedy

  require Logger

  @impl true
  def describe do
    %{
      name: :smoke_noop,
      domain: :ops,
      level: 0,
      reversibility: :reversible,
      blast_radius: :process,
      description: "Do nothing: the heals doctor --smoke heal. Changes nothing."
    }
  end

  @impl true
  def validate(params) when params == %{}, do: {:ok, %{}}
  def validate(params), do: {:error, {:invalid_params, params}}

  @impl true
  def apply(%{}) do
    Logger.info("heal_probe: smoke_noop applied (heals doctor --smoke); nothing changed")
    {:ok, :smoke_noop}
  end

  @impl true
  def rollback(:smoke_noop) do
    Logger.info("heal_probe: smoke_noop undone; nothing changed")
    :ok
  end
end
