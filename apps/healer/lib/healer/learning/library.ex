defmodule Healer.Learning.Library do
  @moduledoc """
  The runbooks kept in the database, as `Healer.Healing.Runbooks` matches
  them: those in `assist` or `auto` (at most #{1_000}, oldest first).

  Read through a cache (an ETS table owned by `Healer.Learning.Server`):
  every change made through `Healer.Learning` clears it, and it is reloaded
  after `cache_ms` (config `:learning`, default 5 s) in any case, so a
  change made by another process (`mix healer.learning` against the same
  database) is seen within that time. Without the table (the server isn't
  running) every read goes to the database.
  """

  require Logger

  import Ecto.Query

  alias Healer.Healing.Runbooks
  alias Healer.Learning.Runbook
  alias Healer.LogText
  alias Healer.Repo

  @table __MODULE__
  @max 1_000

  @doc false
  def table, do: @table

  @doc "The database runbooks that may match, as `Healer.Healing.Runbooks` takes them."
  @spec active() :: [map()]
  def active do
    now = System.monotonic_time(:millisecond)
    ttl = Application.get_env(:healer, :learning, [])[:cache_ms] || 5_000

    case cached() do
      {at, list} when now - at < ttl ->
        list

      _ ->
        list = load()
        put(now, list)
        list
    end
  end

  @doc "Clears the cache: the next read loads from the database."
  @spec invalidate() :: :ok
  def invalidate do
    :ets.delete(@table, :runbooks)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp cached do
    case :ets.lookup(@table, :runbooks) do
      [{:runbooks, at, list}] -> {at, list}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp put(at, list) do
    :ets.insert(@table, {:runbooks, at, list})
  rescue
    ArgumentError -> :ok
  end

  # A database that can't be read gives no database runbooks this time; the
  # config runbooks still match.
  defp load do
    from(r in Runbook,
      where: r.state in ["assist", "auto"],
      order_by: [asc: r.inserted_at],
      limit: @max
    )
    |> Repo.all()
    |> Enum.map(&to_runbook/1)
  rescue
    e ->
      Logger.warning(
        "learning: database runbooks not loaded: #{LogText.quoted(Exception.message(e))}"
      )

      []
  end

  @doc "A stored runbook as `Healer.Healing.Runbooks` matches it."
  @spec to_runbook(Runbook.t()) :: map()
  def to_runbook(%Runbook{} = r) do
    %{
      name: r.name,
      patient: r.patient,
      kind: r.kind,
      source: r.source,
      subject: r.subject,
      exact: r.origin == "learned",
      reason: r.reason || r.name,
      executor: Runbooks.load_executor(r.executor),
      senders: Enum.map(r.senders, &Runbooks.load_executor/1),
      state: r.state,
      origin: r.origin,
      steps: Enum.map(r.steps, &%{remedy: &1["remedy"], params: &1["params"] || %{}})
    }
  end
end
