defmodule Healer.Approvals.Request do
  @moduledoc """
  One approval request: a treatment waiting for people (`Healer.Approvals`).

      pending ─┬─► approved   (enough distinct approvers; the treatment starts)
               ├─► denied     (one approver said no)
               ├─► expired    (nobody answered in time: nothing runs)
               └─► void       (the plan changed: an approval is for the exact steps)

  `view` is what every channel shows (`docs/18`, "What a request shows"),
  frozen when the request is made. It never carries secrets, process state
  or message contents.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{}

  schema "approval_requests" do
    field :treatment_id, :binary_id
    field :patient, :string
    field :incident_id, :binary_id
    field :steps_hash, :string
    field :state, :string, default: "pending"
    field :required, :integer
    field :expires_at, :utc_datetime_usec
    field :proposed_by, :string
    # The principal whose signal opened the incident (the per-sender cap).
    field :principal, :string
    field :view, :map
    field :reason, :string
    field :decided_at, :utc_datetime_usec
    timestamps()
  end
end

defmodule Healer.Approvals.Decision do
  @moduledoc "One approver's answer to a request: `approve` or `deny`, and how it came."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "approval_decisions" do
    field :request_id, :binary_id
    field :approver_id, :string
    field :decision, :string
    field :reason, :string
    field :channel, :string
    # Relayed by an integration (a webhook callback), not signed in to the
    # healer itself.
    field :relayed, :boolean, default: false
    # The credential it was given with (a personal token, a linked OIDC
    # subject), or nil: an approval counts only while it is not revoked.
    field :credential, :string
    field :at, :utc_datetime_usec
    # A case grant this approval asked for (Healer.Grants.asked/1).
    field :grant, :map
  end
end

defmodule Healer.Approvals.Approver do
  @moduledoc """
  A person who may answer approval requests.

    * `id`: short and stable (`alice`, `alice@example.com`); what the intent
      log records.
    * `roles`: `%{"scope" => glob, "role" => role}` entries. The scope is a
      patient glob (`checkout`, `checkout/*`, `*`); the role is `approve`
      (approve and deny), `deny` (deny only), `kill_switch` (turn the
      healer's kill switch on or off; scope `*`) or `policy_reload` (have
      the healer read its signed policy file again; scope `*`).
    * `relays`: the webhooks allowed to relay this person's answers
      (`Healer.Approvals.Webhook`). Empty: answers only through the healer
      itself (the API with a personal token, or IEx).
  """
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{}

  schema "approvers" do
    field :name, :string
    field :roles, {:array, :map}, default: []
    field :relays, {:array, :string}, default: []
    field :disabled_at, :utc_datetime_usec
    # Set by `revoke`: no sign-in without a credential row of its own (OIDC
    # by email, webhook relays) until the approver is saved again.
    field :revoked_at, :utc_datetime_usec
    # The last `revoke` or `disable`, which `save` keeps: an OIDC token
    # issued, or an approval given, at or before it no longer counts.
    field :not_before, :utc_datetime_usec
    timestamps()
  end
end

defmodule Healer.Approvals.Credential do
  @moduledoc """
  A way for an approver to sign in. `method: "token"`: a personal token,
  stored only as a PBKDF2-HMAC-SHA-384 hash with its salt and iteration
  count. Other methods (OIDC: `method: "oidc"`, `subject: "<issuer>|<sub>"`)
  map an outside identity to the approver.
  """
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{}

  schema "approver_credentials" do
    field :approver_id, :string
    field :method, :string
    field :subject, :string
    field :hash, :binary, redact: true
    field :salt, :binary, redact: true
    field :iterations, :integer
    field :revoked_at, :utc_datetime_usec
    # When it was last revoked, kept when an OIDC link is given back: a
    # token issued, or an approval given, at or before it no longer counts.
    field :not_before, :utc_datetime_usec
    timestamps()
  end
end

defmodule Healer.Approvals.Nonce do
  @moduledoc "A webhook callback nonce, kept until its answer could no longer be fresh."
  use Ecto.Schema

  @primary_key false

  schema "approval_nonces" do
    field :webhook, :string, primary_key: true
    field :nonce, :string, primary_key: true
    field :expires_at, :utc_datetime_usec
  end
end
