defmodule Healer.Learning.Server do
  @moduledoc """
  Runs the learning, one event at a time (so candidate updates never race):

    * `[:healer, :treatment, :finished]`: records a candidate
      (`Healer.Learning.Candidates`), moves a learned runbook between assist
      and auto (`Healer.Learning.Track`), and writes the incident's report if
      the incident has closed meanwhile;
    * `[:healer, :treatment, :ended]` (denied, expired or void, never
      run): writes the incident's report if it waited for that treatment;
    * `[:healer, :incident, :closed]`: writes the incident's report
      (`Healer.Learning.Scribe`), unless a treatment of it is still in flight
      (then the treatment's end writes it).

  On start it writes the reports of incidents closed in the last 7 days that
  have none (at most #{100}; incidents closed while the healer was down, or
  by `Healer.Incidents.close_stale/1`). It owns the cache table of
  `Healer.Learning.Library`.

  Off with `config :healer, :learning, enabled: false` (tests turn it on).
  """
  use GenServer

  require Logger

  import Ecto.Query

  alias Healer.Healing.Treatment
  alias Healer.Incidents.Incident
  alias Healer.Learning.{Candidates, Library, Report, Scribe, Track}
  alias Healer.LogText
  alias Healer.Repo

  @events [
    [:healer, :treatment, :finished],
    [:healer, :treatment, :ended],
    [:healer, :incident, :closed]
  ]
  @sweep 100

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Waits until every event sent so far is handled."
  @spec sync() :: :ok
  def sync, do: GenServer.call(__MODULE__, :sync, 30_000)

  @impl true
  def init(:ok) do
    :ets.new(Library.table(), [:named_table, :public, :set, read_concurrency: true])
    :telemetry.detach({__MODULE__, :learning})
    :telemetry.attach_many({__MODULE__, :learning}, @events, &__MODULE__.handle_event/4, nil)
    if enabled?(), do: send(self(), :sweep)
    {:ok, nil}
  end

  @doc false
  def handle_event([:healer, :treatment, :finished], _m, %{treatment: t}, _cfg),
    do: if(enabled?(), do: GenServer.cast(__MODULE__, {:finished, t}))

  # A treatment that ended without running (denied, expired, void): only
  # the report, which may have waited for it.
  def handle_event([:healer, :treatment, :ended], _m, %{treatment: t}, _cfg),
    do: if(enabled?() and t.incident_id, do: GenServer.cast(__MODULE__, {:closed, t.incident_id}))

  def handle_event([:healer, :incident, :closed], _m, %{incident: i}, _cfg),
    do: if(enabled?(), do: GenServer.cast(__MODULE__, {:closed, i.id}))

  @impl true
  def handle_call(:sync, _from, s), do: {:reply, :ok, s}

  @impl true
  def handle_cast({:finished, %Treatment{} = t}, s) do
    safely("treatment #{t.id}", fn ->
      case Candidates.record(t) do
        {:ok, _c} -> :ok
        {:skip, why} -> Logger.debug("learning: no candidate from #{t.id}: #{why}")
      end

      Track.after_run(t)
      if t.incident_id, do: report(t.incident_id)
    end)

    {:noreply, s}
  end

  def handle_cast({:closed, id}, s) do
    safely("incident #{id}", fn -> report(id) end)
    {:noreply, s}
  end

  @impl true
  def handle_info(:sweep, s) do
    safely("sweep", fn ->
      since = DateTime.add(DateTime.utc_now(), -7 * 86_400, :second)

      from(i in Incident,
        left_join: r in Report,
        on: r.incident_id == i.id,
        where: i.status == "closed" and i.closed_at > ^since and is_nil(r.id),
        order_by: [desc: i.closed_at],
        limit: @sweep,
        select: i.id
      )
      |> Repo.all()
      |> Enum.each(&report/1)
    end)

    {:noreply, s}
  end

  defp report(id) do
    case Scribe.write(id) do
      {:ok, _} -> :ok
      {:error, _not_yet} -> :ok
    end
  end

  # Learning never takes the healer down: an event that fails is logged,
  # whether it raised or its query exited (a lost connection, the pool gone).
  defp safely(what, fun) do
    fun.()
  rescue
    e ->
      Logger.error(
        "learning: #{LogText.quoted(what)} failed: #{LogText.quoted(Exception.message(e))}"
      )
  catch
    :exit, reason ->
      Logger.error(
        "learning: #{LogText.quoted(what)} failed: #{LogText.quoted(Exception.format_exit(reason))}"
      )
  end

  defp enabled?, do: Application.get_env(:healer, :learning, [])[:enabled] == true
end
