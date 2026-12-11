defmodule Healer.Healing.Contract.Watch do
  @moduledoc """
  Turns contract breaches into incidents. Every `interval_ms`
  (`config :healer, :contract_watch`, default 5 s) it evaluates the
  contract of each connected patient that has rules beyond the built-in one
  (`Healer.Healing.Health.evaluate/2`). For each such rule that is
  `:degraded` it records a signal through triage:

    * kind `vital`, source `contract/<rule>`, the rule's `severity`;
    * data: the rule's evidence (value, threshold, samples, window);
    * sender `healer:contract`, a principal no probe or ingest token can
      have.

  Each rule is evaluated over every sender's readings, over the patient's
  own (`:patient`), and over the senders of each runbook that treats it
  (`Healer.Healing.Runbooks.contract_senders/2`): it is breached if any of
  these says so. Readings from a principal a runbook leaves out therefore
  can't hide a breach that runbook would treat (a runbook still matches
  only while its own senders breach the rule).

  So a breach is an incident like any other, and a runbook can treat it
  (`contract: "<rule>"`, `Healer.Healing.Runbooks`). While the rule stays
  breached the signal is repeated every `repeat_ms` (default 30 s), which
  keeps the incident open and lets the healer try again once its cooldown
  and budgets allow. The built-in rule raises nothing: its crashes are
  incidents already.

  Bounded: at most `max_patients` patients a round (the first by name; the
  rest are logged and skipped), each within the evaluation's own deadline.
  A round that fails is logged and the next one runs as usual.
  """
  use GenServer

  require Logger

  alias HealCore.Signal
  alias Healer.Healing.Contract.Rule
  alias Healer.Healing.{Contracts, Health, Runbooks}
  alias Healer.{LogText, Triage}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Runs one round now; returns the breaches signalled (tests, and the shell)."
  @spec check() :: [{String.t(), String.t()}]
  def check, do: GenServer.call(__MODULE__, :check, 60_000)

  @impl true
  def init(_opts) do
    schedule()
    {:ok, %{last: %{}}}
  end

  @impl true
  def handle_info(:tick, s) do
    {_sent, s} = sweep(s)
    schedule()
    {:noreply, s}
  end

  @impl true
  def handle_call(:check, _from, s) do
    {sent, s} = sweep(s)
    {:reply, sent, s}
  end

  defp schedule do
    case cfg(:interval_ms, 5_000) do
      ms when is_integer(ms) and ms > 0 -> Process.send_after(self(), :tick, ms)
      _ -> :ok
    end
  end

  defp sweep(s) do
    now = System.monotonic_time(:millisecond)
    repeat = cfg(:repeat_ms, 30_000)

    runbooks = Runbooks.all()

    {sent, last} =
      Enum.reduce(patients(), {[], %{}}, fn patient, acc ->
        patient(patient, runbooks, now, repeat, s, acc)
      end)

    {Enum.reverse(sent), %{s | last: last}}
  rescue
    e ->
      Logger.warning(
        "healer: contract watch round failed: #{LogText.quoted(Exception.message(e))}"
      )

      {[], s}
  catch
    # A query that exits (a lost connection, the pool gone) fails the round
    # too, never the watch.
    :exit, reason ->
      Logger.warning(
        "healer: contract watch round failed: #{LogText.quoted(Exception.format_exit(reason))}"
      )

      {[], s}
  end

  defp patient(patient, runbooks, now, repeat, s, {sent, last}) do
    contract = Contracts.for_patient(patient)
    rules = contract.rules |> Enum.reject(& &1.builtin) |> Map.new(&{&1.name, &1})
    breached = breached(patient, Map.keys(rules), Runbooks.contract_senders(patient, runbooks))

    Enum.reduce(breached, {sent, last}, fn evidence, {sent, last} ->
      key = {patient, evidence.rule}
      before = Map.get(s.last, key)

      if before && now - before < repeat do
        {sent, Map.put(last, key, before)}
      else
        signal(patient, rules[evidence.rule], evidence)
        {[key | sent], Map.put(last, key, now)}
      end
    end)
  end

  # The rules degraded over some sender set (everyone's readings, the
  # patient's own, each runbook's senders), one evidence each: the first
  # set that saw the breach.
  defp breached(patient, names, by_rule) do
    names
    |> Enum.flat_map(fn name ->
      Enum.map([nil, [:patient] | Map.get(by_rule, name, [])], &{&1, name})
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {senders, _} -> senders != nil end)
    |> Enum.flat_map(fn {senders, only} ->
      patient
      |> Health.evaluate(only: Enum.uniq(only), senders: senders)
      |> Map.get(:rules, [])
      |> Enum.filter(&(&1.verdict == :degraded))
    end)
    |> Enum.uniq_by(& &1.rule)
  end

  defp signal(patient, rule, evidence) do
    {:ok, s} =
      Signal.new(%{
        patient: patient,
        kind: :vital,
        source: "contract/" <> rule.name,
        severity: rule.severity,
        data: data(rule, evidence)
      })

    case Triage.ingest(s, Health.contract_sender()) do
      {:ok, _incident} ->
        Logger.info(
          "healer: #{LogText.quoted(patient)} contract rule #{LogText.quoted(rule.name)} breached: " <>
            LogText.quoted(Rule.describe(rule))
        )

      {:error, why} ->
        Logger.warning(
          "healer: breach of #{LogText.quoted(rule.name)} not recorded: #{inspect(why)}"
        )
    end
  end

  defp data(rule, evidence) do
    evidence
    |> Map.drop([:rule, :verdict])
    |> Map.new(fn {k, v} -> {Atom.to_string(k), scalar(v)} end)
    |> Map.put("rule", Rule.describe(rule))
  end

  defp scalar(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: Atom.to_string(v)
  defp scalar(v), do: v

  # Connected patients with rules of their own, at most max_patients.
  defp patients do
    max = cfg(:max_patients, 1_000)

    patients =
      Healer.SessionRegistry
      |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
      |> Enum.uniq()
      |> Enum.filter(fn p -> Enum.any?(Contracts.for_patient(p).rules, &(not &1.builtin)) end)
      |> Enum.sort()

    if length(patients) > max,
      do:
        Logger.warning(
          "healer: contract watch: #{length(patients)} patients, only the first #{max} checked"
        )

    Enum.take(patients, max)
  end

  defp cfg(key, default),
    do: Keyword.get(Application.get_env(:healer, :contract_watch, []), key, default)
end
