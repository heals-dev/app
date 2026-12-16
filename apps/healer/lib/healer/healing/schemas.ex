defmodule Healer.Healing.Treatment do
  @moduledoc """
  A treatment as the healer records it: the runbook that proposed it, the
  policy decision, its steps (with undo refs and outcomes once they run) and
  where it is in the state machine (`docs/11-rollback.md`):

      proposed ─┬─► denied
                ├─► awaiting_approval | suggested ─┬─► denied | expired | void (never run)
                │                                  └─► (approved by people) ─┐
                └─► approved ◄────────────────────────────────────────────────┘
                      │
                      └─► applying ─► verifying ─┬─► kept
                             │                   │
                             └─ step failed ─────┴─► rolling_back ─┬─► rolled_back
                                                                    ├─► rollback_failed
                                                                    └─► kept (a containment
                                                                        step stays: only a
                                                                        person lifts it)
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{}

  schema "treatments" do
    field :patient, :string
    field :incident_id, :binary_id
    field :fingerprint, :string
    field :runbook, :string
    # Which kind of probe may run it (`Healer.Healing.Runbooks`, `executor:`).
    field :executor, :string
    # Whose signals may trigger it (`senders:`); with the executor, whose
    # failures count when it is verified. nil (older rows): the executor only.
    field :senders, {:array, :string}
    # The sender the proposal is charged to (Healer.Approvals.charged/2),
    # for its fair share of the proposal cap.
    field :principal, :string
    # The namespace its runbook's plan was filled with ("" for none; nil for
    # older rows and a person's proposal): `Healer.Approvals` checks a
    # pending request against the runbook as filled for it.
    field :namespace, :string
    field :level, :integer
    field :steps, {:array, :map}
    field :state, :string
    field :decision, :string
    field :reason, :string
    field :session_id, :string
    # Who proposed it: "runbook" (its runbook matched), or "operator" (a human,
    # through `Healer.Healing.propose/3`; later also an agent).
    field :origin, :string, default: "runbook"
    field :proposed_by, :string
    # Advisory notes from similar past incidents (`Healer.Learning.advice/1`).
    # The policy gate never reads them.
    field :advice, :string
    # When it was approved (by the gate or by people): budgets and the
    # cooldown count from here. nil: not approved (yet), or an older row.
    field :started_at, :utc_datetime_usec
    # Whether its incident is a security incident (Healer.Healing.Security):
    # it never runs without a person's approval, and its first steps capture
    # evidence where the executor offers it.
    field :security, :boolean, default: false
    # The grant that let it run without asking (Healer.Grants), if one did.
    field :grant_id, :binary_id
    timestamps()
  end
end

defmodule Healer.Healing.IntentEntry do
  @moduledoc "One entry in the hash-chained intent log."
  use Ecto.Schema

  @primary_key {:seq, :integer, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "intent_log" do
    field :treatment_id, :binary_id
    field :event, :string
    field :data, :map
    field :at, :utc_datetime_usec
    field :prev_hash, :binary
    field :hash, :binary
    field :alg, :string, default: "hmac-sha384"
  end
end
