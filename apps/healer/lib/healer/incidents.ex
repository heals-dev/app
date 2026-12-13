defmodule Healer.Incidents do
  @moduledoc "Reading incidents and their signals."

  import Ecto.Query

  alias Healer.Incidents.{Incident, SignalEvent}
  alias Healer.Repo

  @doc "Open incidents, most recently active first."
  @spec list_open() :: [Incident.t()]
  def list_open do
    Repo.all(from i in Incident, where: i.status == "open", order_by: [desc: i.last_seen_at])
  end

  @doc "All incidents for a patient, most recent first."
  @spec for_patient(String.t()) :: [Incident.t()]
  def for_patient(patient) do
    Repo.all(from i in Incident, where: i.patient == ^patient, order_by: [desc: i.first_seen_at])
  end

  @doc """
  Closes open incidents with no signal for longer than the quiet period.

  Each open incident's process closes it after a quiet period, but only while
  the process runs. Incidents that went quiet while the healer was down would
  otherwise stay open forever, so the healer runs this on startup, and then
  resumes the ones still open (`Healer.Triage.resume_open/0`): their quiet
  timers went with the healer. Returns the number closed.
  """
  @spec close_stale(DateTime.t()) :: non_neg_integer()
  def close_stale(now \\ DateTime.utc_now()) do
    quiet_ms = Application.fetch_env!(:healer, :triage)[:quiet_after_ms]
    cutoff = DateTime.add(now, -quiet_ms, :millisecond)

    {count, _} =
      Repo.update_all(
        from(i in Incident, where: i.status == "open" and i.last_seen_at < ^cutoff),
        set: [status: "closed", closed_at: now, updated_at: now]
      )

    count
  end

  @spec get(Ecto.UUID.t()) :: Incident.t() | nil
  def get(id), do: Repo.get(Incident, id)

  @doc "The signals of one incident, oldest first."
  @spec signals(Ecto.UUID.t()) :: [SignalEvent.t()]
  def signals(incident_id) do
    Repo.all(
      from s in SignalEvent, where: s.incident_id == ^incident_id, order_by: [asc: s.occurred_at]
    )
  end
end
