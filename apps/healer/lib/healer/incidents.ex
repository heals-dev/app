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
