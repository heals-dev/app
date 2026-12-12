defmodule Healer.Retention do
  @moduledoc """
  Bounds the stored signals (`signal_events`), which every accepted signal
  adds to (`config :healer, :retention`):

    * a signal is kept at most `max_age_days` (default 30) after it arrived;
    * a patient keeps at most `max_rows_per_patient` signals (default
      100_000); past that its oldest go first.

  Every `interval_ms` (default 10 minutes; nil: never, tests prune by hand)
  the pruner deletes what is past either bound, in batches of `batch`
  rows, so one round never holds a long lock. Incidents, treatments, their
  reports and the intent log are never touched: the intent log is
  append-only (a database trigger refuses deletes) and is the record of
  what the healer did; an incident keeps its signal count and times when
  its signals go.

  The rate limits bound how fast a sender can add rows; these bound how many
  stay. An operator who needs signals for longer exports them first.
  """
  use GenServer

  import Ecto.Query

  require Logger

  alias Healer.Incidents.SignalEvent
  alias Healer.{LogText, Repo}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Prunes now; returns how many signals were deleted."
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now \\ DateTime.utc_now()) do
    by_age(now) + by_count()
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
        from e in SignalEvent,
          group_by: e.patient,
          having: count(e.id) > ^max,
          select: e.patient
      )

    Enum.reduce(over, 0, fn patient, n ->
      # The newest max rows stay; everything older than the oldest of them goes.
      keep_from =
        Repo.one(
          from e in SignalEvent,
            where: e.patient == ^patient,
            order_by: [desc: e.received_at, desc: e.id],
            offset: ^(max - 1),
            limit: 1,
            select: {e.received_at, e.id}
        )

      n + older(patient, keep_from)
    end)
  end

  defp older(_patient, nil), do: 0

  defp older(patient, {at, id}) do
    batches(fn ->
      from e in SignalEvent,
        where:
          e.patient == ^patient and
            (e.received_at < ^at or (e.received_at == ^at and e.id < ^id)),
        select: e.id
    end)
  end

  # Deletes the rows `query` selects, a batch at a time.
  defp batches(query) do
    batch = cfg(:batch, 10_000)
    ids = Repo.all(query.() |> limit(^batch))

    case ids do
      [] ->
        0

      ids ->
        {n, _} = Repo.delete_all(from e in SignalEvent, where: e.id in ^ids)
        if length(ids) < batch, do: n, else: n + batches(query)
    end
  end

  defp cfg(key, default),
    do: Keyword.get(Application.get_env(:healer, :retention, []), key, default)
end
