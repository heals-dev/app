defmodule Healer.Incidents.Incident do
  @moduledoc "One problem: the open incident collects every signal with its patient and fingerprint."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{}

  schema "incidents" do
    field :patient, :string
    field :fingerprint, :string
    field :kind, :string
    field :source, :string
    field :subject, :string
    field :severity, :string
    field :status, :string, default: "open"
    field :signal_count, :integer, default: 0
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :closed_at, :utc_datetime_usec
    # The principal whose signal opened it (nil: opened before it was kept).
    field :opener, :string
    timestamps()
  end
end

defmodule Healer.Incidents.SignalEvent do
  @moduledoc """
  A stored signal. Unique per patient, sender and signal id, so redelivery is
  harmless and one sender can't claim another's ids.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "signal_events" do
    belongs_to :incident, Healer.Incidents.Incident, type: :binary_id
    field :signal_id, :string
    field :sender, :string
    field :patient, :string
    field :kind, :string
    field :source, :string
    field :subject, :string
    field :severity, :string
    field :data, :map
    field :occurred_at, :utc_datetime_usec
    field :received_at, :utc_datetime_usec
  end
end
