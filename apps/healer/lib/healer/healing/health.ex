defmodule Healer.Healing.Health do
  @moduledoc """
  The patient's health verdict, from its health contract
  (`Healer.Healing.Contracts`, `docs/21-health-contracts.md`):

    * no probe connected for the patient → `:unknown` (never act on it);
    * any rule `:degraded` → `:degraded`;
    * else any rule `:unknown` → `:unknown`;
    * otherwise → `:healthy`.

  A patient without a contract of its own has the built-in contract,
  version 0: a crash or a supervisor giving up in the window is `:degraded`.

  Each rule reads the signals of its window (its own `window_ms`, else the
  healing window). `since:` limits every window to what happened after a
  moment, which is how a treatment is verified: healthy through its settle
  window. It goes by when a signal occurred, not when it arrived, so a crash
  from just before the fix that arrives in the next batch doesn't count
  against it. A signal's time is never later than its arrival plus 30 s
  (`Healer.Incident.Case`), and the queries are also bounded by arrival
  time. An `absent:` rule always looks at its whole window: a heartbeat from
  before the fix still says the patient was alive then.

  `senders:` (a list as `Healer.Healing.Runbooks.allows?/3` takes it) counts
  only signals from those principals. A treatment is verified with its
  runbook's senders and executor, so a principal the runbook leaves out (say
  the patient's own app, for a runbook only heal-k8s may trigger) can't make
  the verdict `:degraded` and have the treatment undone, nor fake a
  recovery. Without it, a signal from anyone counts. The healer's own
  breach signals (`Healer.Healing.Contract.Watch`) never count.

  `require:` names a rule that must see readings: without any in the window
  it is `:unknown`, whatever its `missing:` says. A treatment for a contract
  breach is verified that way: the rule that was breached must be seen to
  be healthy again.

  Bounded: at most `max_samples` readings a rule (the newest), at most
  #{256} distinct senders looked at, and the whole evaluation within
  `timeout_ms` (`config :healer, :contract_eval`); past the deadline the
  verdict is `:unknown`.
  """

  import Ecto.Query

  require Logger

  alias HealCore.Verdict
  alias Healer.Healing.Contract.{Eval, Rule}
  alias Healer.Healing.{Contracts, Runbooks, Smoke}
  alias Healer.Incidents.SignalEvent
  alias Healer.{LogText, Repo}

  @contract_sender "healer:contract"
  @max_senders 256
  @max_skew_ms 30_000

  @doc "The principal of the healer's own breach signals."
  @spec contract_sender() :: String.t()
  def contract_sender, do: @contract_sender

  @spec verdict(String.t(), keyword()) :: Verdict.t()
  def verdict(patient, opts \\ []), do: evaluate(patient, opts).verdict

  @doc """
  The verdict with its evidence: `%{verdict: v, rules: [evidence]}`, one
  entry per rule (`Healer.Healing.Contract.Eval`). Options: `since:`,
  `senders:`, `require:`, `only:` (rule names to evaluate; the others
  are left out) and `timeout_ms:` (a shorter deadline than the configured
  one).
  """
  @spec evaluate(String.t(), keyword()) :: %{verdict: Verdict.t(), rules: [Eval.evidence()]}
  def evaluate(patient, opts \\ []) do
    if Registry.lookup(Healer.SessionRegistry, patient) == [] do
      %{verdict: :unknown, rules: [], why: "no probe connected"}
    else
      rules = rules(patient, opts[:only])

      timeout =
        min(opts[:timeout_ms] || eval_cfg(:timeout_ms, 5_000), eval_cfg(:timeout_ms, 5_000))

      task = Task.async(fn -> Enum.map(rules, &rule(&1, patient, timeout, opts)) end)

      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, evidence} ->
          # The smoke rule only says something while a smoke heal runs.
          evidence = Enum.reject(evidence, &match?(%{rule: "heals/smoke", value: 0}, &1))
          %{verdict: Eval.combine(evidence), rules: evidence}

        _ ->
          Logger.warning(
            "healer: #{LogText.quoted(patient)}: contract evaluation took over #{timeout} ms"
          )

          %{verdict: :unknown, rules: [], why: "evaluation timed out"}
      end
    end
  end

  @doc """
  Whether one rule of the patient's contract is `:degraded`, counting only
  signals from `senders`. A runbook for a contract breach matches only when
  this holds, so a principal the runbook leaves out can't trigger it by
  feeding the rule.
  """
  @spec breached?(String.t(), String.t(), [Runbooks.principals()]) :: boolean()
  def breached?(patient, rule, senders) do
    case evaluate(patient, only: [rule], senders: senders) do
      %{rules: [%{verdict: :degraded}]} -> true
      _ -> false
    end
  end

  # Every contract has the smoke rule too (Healer.Healing.Smoke).
  defp rules(patient, nil), do: Contracts.for_patient(patient).rules ++ [Smoke.rule()]

  defp rules(patient, only),
    do: Enum.filter(rules(patient, nil), &(&1.name in only))

  # One rule's evidence. A failure here (a bad reading the checks missed, a
  # database error or exit) is the rule's `:unknown`, never a crash of the
  # evaluation task, which is linked to the caller.
  defp rule(%Rule{} = r, patient, timeout, opts) do
    now = DateTime.utc_now()
    window = r.window_ms || healing_cfg(:window_ms)
    from = DateTime.add(now, -window, :millisecond)
    from = if r.type != :absent and opts[:since], do: later(from, opts[:since]), else: from
    q = %{patient: patient, from: from, now: now, timeout: timeout, senders: opts[:senders]}
    missing = if opts[:require] == r.name, do: [missing: :unknown], else: []

    r
    |> input(q)
    |> then(fn
      {:adapter, result} -> result
      input -> Eval.rule(r, input, missing)
    end)
    |> Map.put(:window_ms, window)
  rescue
    e ->
      Logger.warning(
        "healer: #{LogText.quoted(patient)}: contract rule #{LogText.quoted(r.name)} failed: " <>
          LogText.quoted(Exception.message(e))
      )

      %{rule: r.name, verdict: :unknown, error: "evaluation failed"}
  catch
    :exit, _reason -> %{rule: r.name, verdict: :unknown, error: "evaluation failed"}
  end

  defp later(a, b), do: if(DateTime.compare(a, b) == :gt, do: a, else: b)

  defp input(%Rule{type: :count} = r, q) do
    severities =
      if r.min_severity,
        do:
          HealCore.Signal.severities()
          |> Enum.drop_while(&(&1 != r.min_severity))
          |> Enum.map(&Atom.to_string/1)

    q
    |> events(r.kinds, r.source, r.subject, severities)
    |> group_by([e], e.sender)
    |> select([e], {e.sender, count(e.id)})
    |> limit(@max_senders)
    |> Repo.all(timeout: q.timeout)
    |> Enum.filter(fn {sender, _n} -> counts?(sender, q) end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.sum()
  end

  defp input(%Rule{type: :absent} = r, q) do
    q
    |> events(["vital"], r.vital, r.subject, nil)
    |> allowed(q)
    |> limit(1)
    |> select([e], 1)
    |> Repo.all(timeout: q.timeout)
    |> length()
  end

  defp input(%Rule{type: :vital} = r, q), do: readings(q, r.vital, r.subject)

  defp input(%Rule{type: :error_rate, vital: {errors, total}}, q),
    do: {readings(q, errors, nil), readings(q, total, nil)}

  defp input(%Rule{type: :error_rate} = r, q), do: readings(q, r.vital, nil)

  defp input(%Rule{type: :adapter} = r, q) do
    ctx = %{
      patient: q.patient,
      from: q.from,
      now: q.now,
      senders: q.senders,
      readings: &readings(q, &1, nil)
    }

    {:adapter, adapter(r, ctx)}
  end

  defp adapter(r, ctx) do
    case r.adapter.evaluate(r.args, ctx) do
      {:ok, v, evidence} when v in [:healthy, :degraded, :unknown] and is_map(evidence) ->
        %{rule: r.name, verdict: v, evidence: LogText.cap(inspect(evidence), 512)}

      other ->
        %{rule: r.name, verdict: :unknown, error: LogText.cap(inspect(other), 256)}
    end
  end

  # The fields of a vital's readings that the engine reads, newest
  # `max_samples` in the window, oldest first. Each field is fetched only in
  # a shape and size the engine can use (a number, a short array, a short
  # string), so a reading costs at most about 4 KiB however big its data:
  # one sender's heavy readings can't make an evaluation slow. Sizes are of
  # the text form, as the healer receives and decodes it, not of the stored
  # form: jsonb keeps 1e308 in a few bytes but prints it as 309 digits. So a
  # number whose text is over 32 bytes (beyond about ±1e31, or a very small
  # fraction) is no reading.
  defp readings(q, vital, subject) do
    q
    |> events(["vital"], vital, subject, nil)
    |> allowed(q)
    |> order_by([e], desc: e.occurred_at)
    |> limit(^eval_cfg(:max_samples, 1_000))
    |> select(
      [e],
      fragment(
        """
        jsonb_build_object(
          'value', CASE WHEN jsonb_typeof(?->'value') = 'number' AND octet_length((?->'value')::text) <= 32 THEN ?->'value' END,
          'count', CASE WHEN jsonb_typeof(?->'count') = 'number' AND octet_length((?->'count')::text) <= 32 THEN ?->'count' END,
          'errors', CASE WHEN jsonb_typeof(?->'errors') = 'number' AND octet_length((?->'errors')::text) <= 32 THEN ?->'errors' END,
          'bounds', CASE WHEN jsonb_typeof(?->'bounds') = 'array' AND octet_length((?->'bounds')::text) <= 2048 THEN ?->'bounds' END,
          'buckets', CASE WHEN jsonb_typeof(?->'buckets') = 'array' AND octet_length((?->'buckets')::text) <= 2048 THEN ?->'buckets' END,
          'cumulative', CASE WHEN jsonb_typeof(?->'cumulative') = 'boolean' THEN ?->'cumulative' END,
          'series', CASE WHEN jsonb_typeof(?->'series') = 'string' AND octet_length(?->>'series') <= 64 THEN ?->'series' END)
        """,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data,
        e.data
      )
    )
    |> Repo.all(timeout: q.timeout)
    |> Enum.reverse()
  end

  defp events(q, kinds, source, subject, severities) do
    arrived_after = DateTime.add(q.from, -@max_skew_ms, :millisecond)

    query =
      from e in SignalEvent,
        where:
          e.patient == ^q.patient and e.kind in ^kinds and e.occurred_at > ^q.from and
            e.received_at > ^arrived_after and e.sender != ^@contract_sender

    query = if source, do: where(query, [e], e.source == ^source), else: query
    query = if subject, do: where(query, [e], e.subject == ^subject), else: query
    if severities, do: where(query, [e], e.severity in ^severities), else: query
  end

  # Only the senders that count: looked up first (at most @max_senders), so
  # the readings' limit is spent on readings that count.
  defp allowed(query, %{senders: nil}), do: query

  defp allowed(query, q) do
    senders =
      query
      |> select([e], e.sender)
      |> distinct(true)
      |> limit(@max_senders)
      |> Repo.all(timeout: q.timeout)
      |> Enum.filter(&counts?(&1, q))

    where(query, [e], e.sender in ^senders)
  end

  defp counts?(_sender, %{senders: nil}), do: true

  defp counts?(sender, q),
    do: Enum.any?(q.senders, &Runbooks.allows?(&1, sender, q.patient))

  defp healing_cfg(key), do: Application.fetch_env!(:healer, :healing)[key]

  defp eval_cfg(key, default),
    do: Keyword.get(Application.get_env(:healer, :contract_eval, []), key, default)
end
