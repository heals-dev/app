defmodule Healer.Healing.Security do
  @moduledoc """
  The security class, by rule (`docs/23-security-response.md`): an incident
  is a security incident when it holds a signal from a source configured as
  security. Nothing is guessed or scored.

      config :healer, :healing,
        security_signals: [
          # every signal this sender sends (Falco through its own token)
          %{sender: "ingest:falco"},
          # only these sources (alert names) and/or kinds of a shared sender
          %{sender: "ingest:alertmanager", sources: ["KyvernoPrivilegedContainer"]},
          %{sender: "ingest:hubble", kinds: ["vital"]}
        ]

  A released healer's policy file (`HEALS_POLICY_FILE`,
  `Healer.Healing.PolicyFile`) replaces `security_signals` with its own
  list, in JSON (`{"sender": "ingest:falco", "sources": [...]}`), each rule
  checked by `check_rule/1`.

  An HTTP ingest token entry with `security: true` (`config :healer,
  :http_ingest, tokens:`) is a rule for its sender too, as `%{sender:
  "ingest:<id>"}`. A rule names an exact sender (a principal, as a
  runbook's `senders:` does): the source and kind of a signal are whatever
  its sender wrote, so a rule never matches another sender's signals, and a
  patient's own app can't pass its signals off as a detector's. At most
  #{64} rules, each with at most #{64} sources and kinds of at most #{255}
  bytes; anything else stops the healer at start (`check/0`).

  For a security incident (`Healer.Healing` and `Healer.Healing.Policy`):

    * every treatment waits for a person's approval, whatever its level or
      the heal mode (`:auto` becomes `:approve`, why `security`); its
      approval request goes out through the approval channels like any
      other, marked `"security": true`;
    * the patient is frozen for auto-heal (`freeze/2`): until a person lifts
      it (`lift/2`), every treatment of the patient, by any executor and for
      any incident, waits for approval (why `security_freeze`). Treatments
      still run once a person approves them: the freeze stops healing
      without a person, not the response. It is kept in `security_freezes`,
      and each freeze and lift is written to the intent log
      (`security_freeze`, `security_freeze_lifted`). A security signal that
      arrives after a lift freezes the patient again; the ones before it
      don't. Each freeze and lift is also announced on the approval
      webhooks (`Healer.Approvals.Webhook.notice/2`), so the people on call
      learn of it without looking. A person with the `lift_freeze` role
      lifts it through the approvals API (`heals lift <patient>`).
  """

  import Ecto.Query

  require Logger

  alias Healer.Approvals.Webhook
  alias Healer.Healing.IntentLog
  alias Healer.Incidents.{Incident, SignalEvent}
  alias Healer.Ingest.Access
  alias Healer.LogText
  alias Healer.Repo

  defmodule Freeze do
    @moduledoc "A patient frozen for auto-heal by a security incident."
    use Ecto.Schema

    @primary_key {:patient, :string, autogenerate: false}
    @timestamps_opts [type: :utc_datetime_usec]

    schema "security_freezes" do
      field :incident_id, :binary_id
      field :frozen_at, :utc_datetime_usec
      field :lifted_at, :utc_datetime_usec
      field :lifted_by, :string
    end
  end

  @max_rules 64
  @max_values 64
  @max_bytes 255
  @who_bytes 64

  @type rule :: %{sender: String.t(), sources: [String.t()] | nil, kinds: [String.t()] | nil}

  @doc "The rules: `security_signals` and the ingest tokens marked `security: true`."
  @spec rules() :: [rule()]
  def rules do
    configured =
      Application.get_env(:healer, :healing, [])
      |> Keyword.get(:security_signals, [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(&%{sender: &1[:sender], sources: &1[:sources], kinds: &1[:kinds]})

    configured ++ token_rules()
  end

  defp configured_raw,
    do: Application.get_env(:healer, :healing, []) |> Keyword.get(:security_signals, [])

  defp token_rules do
    Application.get_env(:healer, :http_ingest, [])
    |> Access.tokens()
    |> Enum.filter(& &1[:security])
    |> Enum.map(&%{sender: &1.principal, sources: nil, kinds: nil})
  end

  @doc "The most rules, configured and from ingest tokens together."
  @spec max_rules() :: pos_integer()
  def max_rules, do: @max_rules

  @doc """
  Checks the rules at start (or `raw`, rules about to replace them, as a
  policy reload does): `:ok` or `{:error, reason}`. The ingest tokens'
  rules count toward the bound.
  """
  @spec check(term()) :: :ok | {:error, String.t()}
  def check(raw \\ configured_raw()) do
    cond do
      not is_list(raw) ->
        {:error, "healing security_signals must be a list of rules"}

      length(raw) + length(token_rules()) > @max_rules ->
        {:error, "healing security_signals: at most #{@max_rules} rules"}

      bad = Enum.find(raw, &(check_rule(&1) != :ok)) ->
        {:error,
         "healing security_signals: #{inspect(bad)} must be %{sender: \"<kind>:<id>\"} " <>
           "with optional sources: and kinds: (lists of 1 to #{@max_values} strings of at most #{@max_bytes} bytes)"}

      true ->
        :ok
    end
  end

  @doc """
  Checks one rule as `check/0` does: `:ok`, or `{:error, {field, why}}`
  naming the field (`:sender`, `:sources`, `:kinds`, or `nil` for the rule
  itself) without its value. The policy file (`Healer.Healing.PolicyFile`)
  names the field in its error.
  """
  @spec check_rule(term()) :: :ok | {:error, {atom() | nil, String.t()}}
  def check_rule(%{sender: sender} = r) do
    cond do
      Map.keys(r) -- [:sender, :sources, :kinds] != [] ->
        {:error, {nil, "only sender, sources and kinds"}}

      not principal?(sender) ->
        {:error,
         {:sender, "must be an exact principal, \"<kind>:<id>\", of at most #{@max_bytes} bytes"}}

      not values?(Map.get(r, :sources)) ->
        {:error, {:sources, values_rule()}}

      not values?(Map.get(r, :kinds)) ->
        {:error, {:kinds, values_rule()}}

      true ->
        :ok
    end
  end

  def check_rule(_r), do: {:error, {nil, "must be a rule with a sender"}}

  defp values_rule,
    do: "must be a list of 1 to #{@max_values} non-empty strings of at most #{@max_bytes} bytes"

  defp principal?(p),
    do:
      is_binary(p) and byte_size(p) <= @max_bytes and String.valid?(p) and
        String.contains?(p, ":")

  defp values?(nil), do: true

  defp values?(list) when is_list(list) and list != [] and length(list) <= @max_values,
    do: Enum.all?(list, &(is_binary(&1) and &1 != "" and byte_size(&1) <= @max_bytes))

  defp values?(_list), do: false

  @doc """
  When the incident's newest security signal was received, or nil when it
  holds none: whether it is a security incident.
  """
  @spec signal_at(Incident.t()) :: DateTime.t() | nil
  def signal_at(%Incident{id: id}) when is_binary(id) do
    case rules() do
      [] ->
        nil

      rules ->
        from(e in SignalEvent, where: e.incident_id == ^id, select: max(e.received_at))
        |> where(^matches(rules))
        |> Repo.one()
    end
  end

  def signal_at(_incident), do: nil

  @doc "Whether the incident holds a signal from a security source."
  @spec incident?(Incident.t()) :: boolean()
  def incident?(incident), do: signal_at(incident) != nil

  defp matches(rules) do
    Enum.reduce(rules, dynamic(false), fn r, acc ->
      one = dynamic([e], e.sender == ^r.sender)
      one = if r.sources, do: dynamic([e], ^one and e.source in ^r.sources), else: one
      one = if r.kinds, do: dynamic([e], ^one and e.kind in ^r.kinds), else: one
      dynamic(^acc or ^one)
    end)
  end

  @doc """
  Freezes the incident's patient for auto-heal, if the incident is a
  security incident and the patient isn't frozen already, nor lifted since
  the incident's newest security signal. `true` when the incident is a
  security incident.
  """
  @spec freeze(Incident.t()) :: boolean()
  def freeze(%Incident{} = incident) do
    case signal_at(incident) do
      nil ->
        false

      at ->
        freeze(incident, at)
        true
    end
  end

  defp freeze(incident, at) do
    now = DateTime.utc_now()

    # Inserted, or set again only when it was lifted before this signal:
    # never twice for one freeze, never undoing a later lift.
    again =
      from f in Freeze,
        where: not is_nil(f.lifted_at) and f.lifted_at < ^at,
        update: [
          set: [incident_id: ^incident.id, frozen_at: ^now, lifted_at: nil, lifted_by: nil]
        ]

    {n, _} =
      Repo.insert_all(
        Freeze,
        [%{patient: incident.patient, incident_id: incident.id, frozen_at: now}],
        on_conflict: again,
        conflict_target: :patient
      )

    if n == 1 do
      {:ok, _} =
        IntentLog.append(nil, "security_freeze", %{
          patient: incident.patient,
          incident: incident.id
        })

      Logger.warning(
        "healer: #{LogText.quoted(incident.patient)} frozen for auto-heal by security incident " <>
          "#{incident.id}: every treatment waits for approval until a person lifts it"
      )

      Webhook.notice(:frozen, %{patient: incident.patient, incident: incident, at: now})
    end

    :ok
  end

  @doc "Whether the patient is frozen for auto-heal."
  @spec frozen?(String.t()) :: boolean()
  def frozen?(patient),
    do: Repo.exists?(from f in Freeze, where: f.patient == ^patient and is_nil(f.lifted_at))

  @doc """
  The patients frozen now: `[%{patient, incident_id, frozen_at}]`, oldest
  first, at most `limit` (default 500).
  """
  @spec frozen(pos_integer()) :: [map()]
  def frozen(limit \\ 500) do
    from(f in Freeze,
      where: is_nil(f.lifted_at),
      order_by: f.frozen_at,
      limit: ^limit,
      select: %{patient: f.patient, incident_id: f.incident_id, frozen_at: f.frozen_at}
    )
    |> Repo.all()
  end

  @doc """
  A person lifts the patient's freeze, as `by:` (who, recorded), with an
  optional `reason:` (recorded, at most #{1_000} bytes). Written to the
  intent log first: if that fails, the freeze stays. `:ok`, or
  `{:error, :not_frozen | :invalid_by | :not_recorded}`.
  """
  @spec lift(String.t(), keyword()) :: :ok | {:error, :not_frozen | :invalid_by | :not_recorded}
  def lift(patient, opts) do
    by = opts[:by]

    cond do
      not (is_binary(by) and by != "") ->
        {:error, :invalid_by}

      not frozen?(patient) ->
        {:error, :not_frozen}

      true ->
        by = LogText.cap(by, @who_bytes)
        reason = opts[:reason] && LogText.cap(opts[:reason], 1_000)

        case logged(patient, by, reason) do
          :ok ->
            Repo.update_all(
              from(f in Freeze, where: f.patient == ^patient and is_nil(f.lifted_at)),
              set: [lifted_at: DateTime.utc_now(), lifted_by: by]
            )

            Logger.warning(
              "healer: #{LogText.quoted(patient)} security freeze lifted by #{LogText.quoted(by)}"
            )

            Webhook.notice(:lifted, %{patient: patient, by: by, reason: reason})
            :ok

          :error ->
            {:error, :not_recorded}
        end
    end
  end

  defp logged(patient, by, reason) do
    data =
      if reason,
        do: %{patient: patient, by: by, reason: reason},
        else: %{patient: patient, by: by}

    case IntentLog.append(nil, "security_freeze_lifted", data) do
      {:ok, _} -> :ok
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end
end
