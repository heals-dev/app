defmodule Healer.Retention do
  @moduledoc """
  Bounds the stored signals (`signal_events`), which every accepted signal
  adds to (`config :healer, :retention`):

    * a signal is kept at most `max_age_days` (default 30) after it arrived;
    * a patient keeps at most `max_rows_per_patient` signals (default
      100_000). Past that the senders with the most rows give them up
      first, their oldest first, down to a level that fits: a sender that
      floods a patient evicts its own signals, not the other senders' (an
      operator probe's evidence);
    * a sender keeps at most `max_rows_per_sender` signals for all its
      patients together (default 1_000_000), its oldest go first: a sender
      allowed for any patient can't spread a flood over made-up patient
      names to pass the per-patient bound;
    * a closed incident that no treatment refers to is deleted
      `max_age_days` after it closed (with any signals it still has);
    * of those closed untreated incidents, a patient keeps at most
      `max_closed_incidents_per_patient` (default 10_000) and all patients
      together at most `max_closed_incidents` (default 1_000_000), the
      oldest (by first seen) going first: a sender that opens incident
      after incident with ever new sources can't fill the table for 30
      days. The per-patient bound reads an index on (patient,
      first_seen_at).

  Every `interval_ms` (default 10 minutes; nil: never, tests prune by hand)
  the pruner deletes what is past either bound, in batches of `batch`
  rows, so one round never holds a long lock. Treated incidents, treatments,
  their reports and the intent log are never touched: the intent log is
  append-only (a database trigger refuses deletes) and is the record of
  what the healer did; an incident keeps its signal count and times when
  its signals go.

  Each bound is its own step: one that fails (a query past its timeout,
  `query_timeout_ms`, default 5 minutes) is logged and the others still
  run. The per-sender bound reads an index on (sender, received_at, id).

  The rate limits bound how fast a sender can add rows; these bound how many
  stay. An operator who needs signals for longer exports them first.
  """
  use GenServer

  import Ecto.Query

  require Logger

  alias Healer.Healing.Treatment
  alias Healer.Incidents.{Incident, SignalEvent}
  alias Healer.{LogText, Repo}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Prunes now; returns how many signals were deleted."
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now \\ DateTime.utc_now()) do
    [
      by_age: fn -> by_age(now) end,
      by_count: &by_count/0,
      by_sender: &by_sender/0,
      old_incidents: fn -> old_incidents(now) end,
      closed_by_count: &closed_by_count/0,
      closed_total: &closed_total/0
    ]
    |> Enum.map(fn {name, step} -> step(name, step) end)
    |> Enum.sum()
  end

  # One bound; a failure is logged and counts nothing, so the next still runs.
  defp step(name, fun) do
    fun.()
  rescue
    e ->
      Logger.warning("healer: pruning (#{name}) failed: #{LogText.quoted(Exception.message(e))}")
      0
  catch
    :exit, reason ->
      Logger.warning(
        "healer: pruning (#{name}) failed: #{LogText.quoted(Exception.format_exit(reason))}"
      )

      0
  end

  @impl true
  def init(_opts) do
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:prune, s) do
    try do
      n = prune()
      if n > 0, do: Logger.info("healer: pruned #{n} stored signals")
    rescue
      e -> Logger.warning("healer: pruning failed: #{LogText.quoted(Exception.message(e))}")
    catch
      :exit, reason ->
        Logger.warning("healer: pruning failed: #{LogText.quoted(Exception.format_exit(reason))}")
    end

    schedule()
    {:noreply, s}
  end

  defp schedule do
    case cfg(:interval_ms, 600_000) do
      ms when is_integer(ms) and ms > 0 -> Process.send_after(self(), :prune, ms)
      _ -> :ok
    end
  end

  defp by_age(now) do
    cutoff = DateTime.add(now, -cfg(:max_age_days, 30) * 86_400, :second)
    batches(fn -> from(e in SignalEvent, where: e.received_at < ^cutoff, select: e.id) end)
  end

  defp by_count do
    max = cfg(:max_rows_per_patient, 100_000)

    over =
      Repo.all(
        from(e in SignalEvent,
          group_by: e.patient,
          having: count(e.id) > ^max,
          select: e.patient
        ),
        opts()
      )

    Enum.reduce(over, 0, fn patient, n ->
      senders =
        Repo.all(
          from(e in SignalEvent,
            where: e.patient == ^patient,
            group_by: e.sender,
            select: {e.sender, count(e.id)}
          ),
          opts()
        )

      level = level(Enum.map(senders, &elem(&1, 1)), max)

      Enum.reduce(senders, n, fn
        {sender, rows}, n when rows > level ->
          n + keep_newest(dynamic([e], e.patient == ^patient and e.sender == ^sender), level)

        _, n ->
          n
      end)
    end)
  end

  # The most rows each sender may keep so that all of them fit in `max`: the
  # largest level L with the sum of min(rows, L) at most max.
  defp level(counts, max) do
    fits? = fn l -> Enum.reduce(counts, 0, &(min(&1, l) + &2)) <= max end
    search(0, Enum.max(counts, fn -> 0 end), fits?)
  end

  defp search(lo, hi, _fits?) when lo >= hi, do: lo

  defp search(lo, hi, fits?) do
    mid = div(lo + hi + 1, 2)
    if fits?.(mid), do: search(mid, hi, fits?), else: search(lo, mid - 1, fits?)
  end

  defp by_sender do
    max = cfg(:max_rows_per_sender, 1_000_000)

    Repo.all(
      from(e in SignalEvent,
        group_by: e.sender,
        having: count(e.id) > ^max,
        select: e.sender
      ),
      opts()
    )
    |> Enum.reduce(0, fn sender, n -> n + keep_newest(dynamic([e], e.sender == ^sender), max) end)
  end

  # Of the rows `where` selects, the newest `keep` stay; the older ones go.
  defp keep_newest(where, keep) do
    keep_from =
      if keep > 0,
        do:
          Repo.one(
            from(e in SignalEvent,
              where: ^where,
              order_by: [desc: e.received_at, desc: e.id],
              offset: ^(keep - 1),
              limit: 1,
              select: {e.received_at, e.id}
            ),
            opts()
          ),
        else: :all

    older(where, keep_from)
  end

  defp older(_where, nil), do: 0

  defp older(where, :all),
    do: batches(fn -> from(e in SignalEvent, where: ^where, select: e.id) end)

  defp older(where, {at, id}) do
    batches(fn ->
      from e in SignalEvent,
        where: ^where,
        where: e.received_at < ^at or (e.received_at == ^at and e.id < ^id),
        select: e.id
    end)
  end

  # Closed incidents past max_age_days that no treatment refers to. Their
  # signals go with them (the foreign key deletes them); the count is of
  # incidents.
  defp old_incidents(now) do
    cutoff = DateTime.add(now, -cfg(:max_age_days, 30) * 86_400, :second)
    delete_untreated(dynamic([i], i.closed_at < ^cutoff))
  end

  # A patient's closed untreated incidents past max_closed_incidents_per_patient,
  # oldest first.
  defp closed_by_count do
    max = cfg(:max_closed_incidents_per_patient, 10_000)

    Repo.all(
      from(i in untreated(dynamic(true)),
        group_by: i.patient,
        having: count(i.id) > ^max,
        select: i.patient
      ),
      opts()
    )
    |> Enum.reduce(0, fn patient, n ->
      n + keep_newest_untreated(dynamic([i], i.patient == ^patient), max)
    end)
  end

  # All closed untreated incidents past max_closed_incidents, oldest first.
  defp closed_total do
    max = cfg(:max_closed_incidents, 1_000_000)

    if Repo.aggregate(untreated(dynamic(true)), :count, opts()) > max,
      do: keep_newest_untreated(dynamic(true), max),
      else: 0
  end

  # Of the closed untreated incidents `where` selects, the newest `keep` (by
  # first seen) stay; the older ones go.
  defp keep_newest_untreated(where, keep) do
    keep_from =
      if keep > 0,
        do:
          Repo.one(
            from(i in untreated(where),
              order_by: [desc: i.first_seen_at, desc: i.id],
              offset: ^(keep - 1),
              limit: 1,
              select: {i.first_seen_at, i.id}
            ),
            opts()
          )

    case keep_from do
      nil ->
        if keep > 0, do: 0, else: delete_untreated(where)

      {at, id} ->
        delete_untreated(
          dynamic(
            [i],
            ^where and (i.first_seen_at < ^at or (i.first_seen_at == ^at and i.id < ^id))
          )
        )
    end
  end

  defp untreated(where),
    do:
      from(i in Incident,
        as: :i,
        where:
          i.status == "closed" and
            not exists(from t in Treatment, where: t.incident_id == parent_as(:i).id),
        where: ^where
      )

  # Deletes the closed untreated incidents `where` selects, a batch at a time.
  defp delete_untreated(where) do
    batch = cfg(:batch, 10_000)
    ids = Repo.all(from(i in untreated(where), select: i.id, limit: ^batch), opts())

    case ids do
      [] ->
        0

      ids ->
        {n, _} = Repo.delete_all(from(i in Incident, where: i.id in ^ids), opts())
        if length(ids) < batch, do: n, else: n + delete_untreated(where)
    end
  end

  # Deletes the rows `query` selects, a batch at a time.
  defp batches(query) do
    batch = cfg(:batch, 10_000)
    ids = Repo.all(query.() |> limit(^batch), opts())

    case ids do
      [] ->
        0

      ids ->
        {n, _} = Repo.delete_all(from(e in SignalEvent, where: e.id in ^ids), opts())
        if length(ids) < batch, do: n, else: n + batches(query)
    end
  end

  # The pruning queries read whole tables: longer than the default 15 s.
  defp opts, do: [timeout: cfg(:query_timeout_ms, 300_000)]

  defp cfg(key, default),
    do: Keyword.get(Application.get_env(:healer, :retention, []), key, default)
end
