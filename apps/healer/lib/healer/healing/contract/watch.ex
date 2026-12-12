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

  Each rule is evaluated over every sender's readings, over the rule's own
  `senders:` (default the patient's own probe, `:patient`), over the
  senders of each runbook that treats it
  (`Healer.Healing.Runbooks.contract_senders/2`), and over each of the
  last #{8} principals that sent the patient signals in the rules' window,
  and #{8} more of the others in turn (a different #{8} each round, in name
  order, of at most #{1_000} senders), alone: it is breached if any of these
  says so. Readings from one principal
  therefore can't hide a breach another reports, whether or not a runbook
  treats it, nor can newer readings from many principals keep an older
  sender out of every round (a runbook still matches only while its own senders breach the
  rule). Nor can they fill a window that the rule's senders left empty: a
  heartbeat the patient stopped sending is a breach even while another
  principal sends one in its name.

  So a breach is an incident like any other, and a runbook can treat it
  (`contract: "<rule>"`, `Healer.Healing.Runbooks`). While the rule stays
  breached the signal is repeated every `repeat_ms` (default 30 s), which
  keeps the incident open and lets the healer try again once its cooldown
  and budgets allow. The built-in rule raises nothing: its crashes are
  incidents already.

  Bounded and fair: at most `max_patients` patients a round, taken in name
  order from where the last round stopped (a cursor), so a sender with many
  sessions can't keep the others out of every round. Patients are evaluated
  `concurrency` at a time (default 4), each within `patient_timeout_ms`
  (default 15 s), which its sender sets share (a set slow to evaluate is
  `:unknown` on its own and leaves time for the others), and a round stops
  at `round_ms` (default 30 s); the next
  one carries on from there. A patient whose evaluation or signal fails is
  logged and skipped; the round carries on with the rest.
  """
  use GenServer

  import Ecto.Query

  require Logger

  alias HealCore.Signal
  alias Healer.Healing.Contract.Rule
  alias Healer.Healing.{Contracts, Health, Runbooks}
  alias Healer.Incidents.SignalEvent
  alias Healer.{LogText, Repo, Triage}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Runs one round now; returns the breaches signalled (tests, and the shell)."
  @spec check() :: [{String.t(), String.t()}]
  def check, do: GenServer.call(__MODULE__, :check, 60_000)

  @impl true
  def init(_opts) do
    schedule()
    {:ok, %{last: %{}, cursor: nil, turn: 0}}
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
    deadline = now + cfg(:round_ms, 30_000)
    repeat = cfg(:repeat_ms, 30_000)
    runbooks = Runbooks.all()
    {round, all} = patients(s.cursor)
    turn = s.turn

    {sent, last, cursor, seen} =
      round
      |> Task.async_stream(&{&1, evaluated(&1, runbooks, turn)},
        max_concurrency: cfg(:concurrency, 4),
        timeout: cfg(:patient_timeout_ms, 15_000),
        on_timeout: :kill_task,
        ordered: true,
        zip_input_on_exit: true
      )
      |> Stream.zip(round)
      |> Enum.reduce_while({[], %{}, s.cursor, MapSet.new()}, fn {result, patient}, acc ->
        if System.monotonic_time(:millisecond) > deadline do
          Logger.warning(
            "healer: contract watch round past #{cfg(:round_ms, 30_000)} ms; it carries on next round"
          )

          {:halt, acc}
        else
          {:cont, consume(result, patient, now, repeat, s, acc)}
        end
      end)

    # Connected patients this round didn't reach keep their repeat timers.
    kept = for {p, _} = k <- Map.keys(s.last), p in all, p not in seen, do: k
    last = Map.merge(Map.take(s.last, kept), last)
    {Enum.reverse(sent), %{s | last: last, cursor: cursor, turn: turn + 1}}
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

  defp consume(
         {:ok, {patient, {:ok, rules, breached}}},
         patient,
         now,
         repeat,
         s,
         {sent, last, _, seen} = acc
       ) do
    {sent, last} = patient(patient, rules, breached, now, repeat, s, {sent, last})
    {sent, last, patient, MapSet.put(seen, patient)}
  rescue
    # A raise while signalling one patient's breaches skips that patient
    # only: it counts as seen and the cursor moves past it, so the next
    # round doesn't fail at the same name before reaching the others.
    e ->
      skipped(patient, Exception.message(e), acc)
  end

  defp consume(other, patient, _now, _repeat, _s, acc) do
    why =
      case other do
        {:ok, {_, {:error, why}}} -> why
        {:exit, {_, reason}} -> Exception.format_exit(reason)
        {:exit, reason} -> Exception.format_exit(reason)
      end

    skipped(patient, why, acc)
  end

  defp skipped(patient, why, {sent, last, _, seen}) do
    Logger.warning(
      "healer: contract watch: #{LogText.quoted(patient)} skipped: #{LogText.quoted(why)}"
    )

    {sent, last, patient, MapSet.put(seen, patient)}
  end

  # In a task: the patient's rules and those breached now.
  defp evaluated(patient, runbooks, turn) do
    contract = Contracts.for_patient(patient)
    rules = contract.rules |> Enum.reject(& &1.builtin) |> Map.new(&{&1.name, &1})
    by_rule = Runbooks.contract_senders(patient, runbooks)
    reporters = reporters(patient, Map.values(rules), turn)
    {:ok, rules, breached(patient, rules, by_rule, reporters)}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, Exception.format_exit(reason)}
  end

  defp patient(patient, rules, breached, now, repeat, s, {sent, last}) do
    Enum.reduce(breached, {sent, last}, fn evidence, {sent, last} ->
      key = {patient, evidence.rule}
      before = Map.get(s.last, key)

      cond do
        before && now - before < repeat -> {sent, Map.put(last, key, before)}
        signal(patient, rules[evidence.rule], evidence) -> {[key | sent], Map.put(last, key, now)}
        true -> {sent, last}
      end
    end)
  end

  # The principals that sent the patient signals in the longest window of
  # its rules: the @max_reporters newest, and @max_reporters of the others
  # (in name order, of the @max_senders newest) in turn, a different slice
  # each round. Each is also a set of its own (breached/4), so one sender's
  # healthy readings can't hide another's breach even when no runbook names
  # the other, and many senders' newer readings can't keep an older one out
  # of every round: it is evaluated within a few rounds.
  @max_reporters 8
  @max_senders 1_000

  defp reporters(_patient, [], _turn), do: []

  defp reporters(patient, rules, turn) do
    window =
      rules
      |> Enum.map(&(&1.window_ms || Application.fetch_env!(:healer, :healing)[:window_ms]))
      |> Enum.max()

    since = DateTime.add(DateTime.utc_now(), -window, :millisecond)

    Repo.all(
      from e in SignalEvent,
        where:
          e.patient == ^patient and e.received_at > ^since and
            e.sender != ^Health.contract_sender(),
        group_by: e.sender,
        order_by: [desc: max(e.received_at)],
        limit: @max_senders,
        select: e.sender
    )
    |> Enum.split(@max_reporters)
    |> then(fn {newest, others} -> newest ++ in_turn(Enum.sort(others), turn) end)
  end

  defp in_turn([], _turn), do: []

  defp in_turn(others, turn) do
    n = length(others)

    others
    |> Stream.cycle()
    |> Stream.drop(rem(turn * @max_reporters, n))
    |> Enum.take(min(@max_reporters, n))
  end

  # The rules degraded over some sender set (everyone's readings, the
  # rule's senders, each runbook's senders, the patient's own and each
  # recent reporter's alone), one evidence each: the first set that saw the
  # breach. Over a reporter's alone (and the patient's own, when the rule
  # names other senders), a rule degraded by an empty window (no readings:
  # `absent`, a count that 0 breaches, `missing: degraded`) doesn't count:
  # that sender may never report the vital, and the rule doesn't expect it
  # to. Everyone's, the rule's senders' and a runbook's senders' do.
  defp breached(patient, rules, by_rule, reporters) do
    rules
    |> Enum.flat_map(fn {name, rule} ->
      trusted = Enum.uniq([nil, rule.senders || [:patient] | Map.get(by_rule, name, [])])
      single = [[:patient] | Enum.map(reporters, &[&1])] -- trusted
      Enum.map(trusted, &{&1, {name, :any}}) ++ Enum.map(single, &{&1, {name, :seen}})
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {senders, _} -> senders != nil end)
    |> then(fn sets -> Enum.map(sets, &{&1, set_budget(length(sets))}) end)
    |> Enum.flat_map(fn {{senders, only}, budget} ->
      seen_only = for {name, :seen} <- only, into: MapSet.new(), do: name

      patient
      |> Health.evaluate(
        only: only |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
        senders: senders,
        timeout_ms: budget
      )
      |> Map.get(:rules, [])
      |> Enum.filter(&(&1.verdict == :degraded))
      |> Enum.reject(&(MapSet.member?(seen_only, &1.rule) and Map.get(&1, :samples) == 0))
    end)
    |> Enum.uniq_by(& &1.rule)
  end

  # Each sender set's share of the patient's time: a set whose readings are
  # slow to evaluate (one sender's heavy readings) is `:unknown` on its own,
  # and the sets after it are still evaluated within the patient's deadline.
  defp set_budget(sets),
    do: max(div(cfg(:patient_timeout_ms, 15_000) * 4, 5 * max(sets, 1)), 1)

  # A signal Signal.new refuses (a patient name it can't take, such as one
  # holding 0x1F) is that breach's failure, never the round's.
  defp signal(patient, rule, evidence) do
    with {:ok, s} <-
           Signal.new(%{
             patient: patient,
             kind: :vital,
             source: "contract/" <> rule.name,
             severity: rule.severity,
             data: data(rule, evidence)
           }),
         {:ok, _incident} <- safe_ingest(s) do
      Logger.info(
        "healer: #{LogText.quoted(patient)} contract rule #{LogText.quoted(rule.name)} breached: " <>
          LogText.quoted(Rule.describe(rule))
      )

      true
    else
      {:error, why} ->
        Logger.warning(
          "healer: #{LogText.quoted(patient)} breach of #{LogText.quoted(rule.name)} not recorded: " <>
            LogText.quoted(why)
        )

        false
    end
  end

  # A stuck incident process (a call that times out) is this breach's
  # failure, never the round's.
  defp safe_ingest(s) do
    Triage.ingest(s, Health.contract_sender())
  catch
    :exit, reason -> {:error, {:triage_failed, Exception.format_exit(reason)}}
  end

  defp data(rule, evidence) do
    evidence
    |> Map.drop([:rule, :verdict])
    |> Map.new(fn {k, v} -> {Atom.to_string(k), scalar(v)} end)
    |> Map.put("rule", Rule.describe(rule))
  end

  defp scalar(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: Atom.to_string(v)
  defp scalar(v), do: v

  # Connected patients with rules of their own: this round's (at most
  # max_patients, in name order after `cursor`, wrapping round) and all.
  defp patients(cursor) do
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
          "healer: contract watch: #{length(patients)} patients, #{max} checked this round"
        )

    {after_cursor, up_to} = Enum.split_with(patients, &(cursor != nil and &1 > cursor))
    {Enum.take(after_cursor ++ up_to, max), patients}
  end

  defp cfg(key, default),
    do: Keyword.get(Application.get_env(:healer, :contract_watch, []), key, default)
end
