defmodule Healer.Learning.Report do
  @moduledoc """
  The Scribe's post-incident report (`Healer.Learning.Scribe`): one per
  incident, immutable once written. The database refuses any change except
  setting `summary` once, the place kept for a later agent-written summary.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "incident_reports" do
    field :incident_id, :binary_id
    field :patient, :string
    field :fingerprint, :string
    # kept | rolled_back | frozen | denied | not_run | untreated
    field :outcome, :string
    field :report, :map
    field :summary, :string
    field :written_at, :utc_datetime_usec
  end
end

defmodule Healer.Learning.Candidate do
  @moduledoc """
  A runbook candidate: a trigger (patient, kind, source, subject) and the steps
  of a kept, human-approved treatment for it, with the evidence (the incidents
  it was kept on, newest first, capped). Only a human promotes or rejects it
  (`Healer.Learning.promote/2`, `reject/2`).
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{}

  schema "runbook_candidates" do
    field :patient, :string
    field :kind, :string
    field :source, :string
    field :subject, :string
    field :steps, {:array, :map}
    field :steps_hash, :string
    field :executor, :string
    field :senders, {:array, :string}
    field :level, :integer
    field :reversible, :boolean
    # pending | promoted | rejected
    field :state, :string, default: "pending"
    field :kept_count, :integer, default: 0
    field :evidence, {:array, :binary_id}, default: []
    field :decided_by, :string
    field :decided_at, :utc_datetime_usec
    field :runbook, :string
    timestamps()
  end
end

defmodule Healer.Learning.Runbook do
  @moduledoc """
  A runbook kept in the database, loaded next to the config runbooks
  (`Healer.Healing.Runbooks.all/0`). Same trigger and steps as a config
  runbook, plus where it came from (`origin`: `learned`, promoted from a
  candidate, or `human`) and its `state`: `assist` (every run needs a human's
  approval), `auto` (the policy gate decides, as for a config runbook) or
  `retired` (never matches).
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{}

  schema "runbooks" do
    field :name, :string
    field :patient, :string
    field :kind, :string
    field :source, :string
    field :subject, :string
    field :reason, :string
    field :steps, {:array, :map}
    field :executor, :string
    field :senders, {:array, :string}
    field :origin, :string
    field :state, :string
    field :candidate_id, :binary_id
    field :promoted_by, :string
    field :state_changed_at, :utc_datetime_usec
    timestamps()
  end
end
