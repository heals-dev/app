defmodule Healer.Approvals.Channel do
  @moduledoc """
  A way approval requests reach people and their answers come back.

  Every channel shows the same request (`Healer.Approvals.present/1`) and
  hands answers to the same rules (`Healer.Healing.decide/4`): the approver
  must be known, hold the role for the patient, not be the proposer, and not
  have answered already. A channel only says *who* answered and *how* that
  was proven; it never decides whether the answer counts.

  Several channels can be on at once (`config :healer, :approvals,
  channels: [...]`). A channel not in the list neither delivers nor takes
  answers (the shell's `Healer.Approvals.Channel.IEx` always may). Built:

    * `Healer.Approvals.Channel.API`: the approvals API and the `heals` CLI
      on top of it. People pull requests; answers carry a personal token.
    * `Healer.Approvals.Webhook`: posts each request and its changes, signed,
      to configured URLs; answers come back through a signed callback that
      relays a named approver's decision.
    * `Healer.Approvals.Channel.IEx`: `Healer.Healing.approve/2` and `deny/2`
      in the healer's shell, by a named approver.

  Chat (Mattermost, Slack, Teams), email and a FIDO/biometric gate are later
  channels behind this same behaviour.
  """

  alias Healer.Approvals.Approver

  @typedoc "What a channel says about itself."
  @type description :: %{
          name: String.t(),
          delivers: boolean(),
          answers: boolean(),
          proof: String.t()
        }

  @typedoc "A verified answer: who said what about which request."
  @type answer :: %{
          optional(:extra_roles) => [map()],
          request_id: Ecto.UUID.t(),
          decision: :approve | :deny,
          approver: Approver.t(),
          steps_hash: String.t() | nil,
          reason: String.t() | nil,
          channel: String.t(),
          relayed: boolean(),
          auth: map()
        }

  @doc "Name, whether it delivers requests, whether it takes answers, how answers are proven."
  @callback describe() :: description()

  @doc """
  Delivers a request event (`:requested` when made, `:updated` on every
  change) to people. Must not block: queue and return.
  """
  @callback deliver(event :: :requested | :updated, request :: map()) :: :ok

  @doc "Checks an incoming answer and says who gave it, or why it is refused."
  @callback verify(input :: term()) :: {:ok, answer()} | {:error, atom()}

  @doc "The configured channels."
  @spec enabled() :: [module()]
  def enabled,
    do:
      Application.get_env(:healer, :approvals, [])[:channels] ||
        [Healer.Approvals.Channel.API, Healer.Approvals.Webhook]

  @doc "Whether `channel` is among the configured channels."
  @spec on?(module()) :: boolean()
  def on?(channel), do: channel in enabled()

  @doc """
  Tells every channel about a request event. A channel that fails is logged
  and skipped: delivery never decides anything.
  """
  @spec notify(:requested | :updated, map()) :: :ok
  def notify(event, request) do
    for ch <- enabled() do
      try do
        ch.deliver(event, request)
      rescue
        e ->
          require Logger

          Logger.warning(
            "approvals: #{inspect(ch)} could not deliver: #{Healer.LogText.quoted(Exception.message(e))}"
          )
      end
    end

    :ok
  end
end

defmodule Healer.Approvals.Channel.API do
  @moduledoc """
  The approvals API (`Healer.Approvals.Router`) and the `heals` CLI. People
  pull pending requests; nothing is pushed. Answers are taken only while
  this channel is in `channels` (`:channel_off` otherwise). An answer is proven by a bearer
  token (`Authorization: Bearer`): the approver's personal token, checked
  against its stored hash, or an OIDC token (`Healer.Approvals.OIDC`).
  """
  @behaviour Healer.Approvals.Channel

  alias Healer.Approvals.Approvers

  @impl true
  def describe,
    do: %{
      name: "api",
      delivers: false,
      answers: true,
      proof: "personal token or OIDC token (Bearer)"
    }

  @impl true
  def deliver(_event, _request), do: :ok

  @doc """
  An answer from `bearer:` (a token), or from an `approver:` the API
  already authenticated, with how (`auth:`).
  """
  @impl true
  def verify(%{request_id: id, decision: decision} = input)
      when decision in [:approve, :deny] do
    if Healer.Approvals.Channel.on?(__MODULE__),
      do: verify_on(id, decision, input),
      else: {:error, :channel_off}
  end

  def verify(_input), do: {:error, :invalid}

  defp verify_on(id, decision, input) do
    case input[:approver] || Approvers.authenticate(input[:bearer] || "") do
      %Healer.Approvals.Approver{} = approver ->
        answer(approver, input[:auth], id, decision, input)

      {:ok, approver, auth} ->
        answer(approver, auth, id, decision, input)

      :error ->
        {:error, :unauthorized}
    end
  end

  defp answer(approver, auth, id, decision, input),
    do:
      {:ok,
       %{
         request_id: id,
         decision: decision,
         approver: approver,
         steps_hash: input[:steps_hash],
         reason: input[:reason],
         channel: "api",
         relayed: false,
         auth: auth_entry(auth),
         extra_roles: extra_roles(auth)
       }}

  # An OIDC token's group roles: they hold for this request, and the
  # decision re-reads the approver's own (`Approvers.current/3`).
  defp extra_roles(%{group_roles: roles}) when is_list(roles), do: roles
  defp extra_roles(_auth), do: []

  # What the intent log records about how the approver signed in: the
  # method, and the token's credential id or the OIDC issuer and subject;
  # for OIDC also when the token was issued and when it ends
  # (`Approvers.current/3` checks both).
  defp auth_entry(%{method: _} = auth),
    do: Map.take(auth, [:method, :credential, :issuer, :subject, :via, :issued_at, :expires_at])

  defp auth_entry(_auth), do: %{method: "unknown"}
end

defmodule Healer.Approvals.Channel.IEx do
  @moduledoc """
  The healer's own shell: `Healer.Healing.approve/2` and `deny/2`. Whoever
  has the shell can already do anything the healer can, so the answer is
  taken as the named approver's; the approver must still exist and hold the
  role.
  """
  @behaviour Healer.Approvals.Channel

  alias Healer.Approvals.Approvers

  @impl true
  def describe,
    do: %{name: "iex", delivers: false, answers: true, proof: "access to the healer's shell"}

  @impl true
  def deliver(_event, _request), do: :ok

  @impl true
  def verify(%{by: by, request_id: id, decision: decision} = input)
      when decision in [:approve, :deny] do
    case Approvers.get(by) do
      nil ->
        {:error, :unknown_approver}

      approver ->
        {:ok,
         %{
           request_id: id,
           decision: decision,
           approver: approver,
           steps_hash: input[:steps_hash],
           reason: input[:reason],
           channel: "iex",
           relayed: false,
           auth: %{method: "shell"}
         }}
    end
  end

  def verify(_input), do: {:error, :invalid}
end
