defmodule Healer.Grants.Grant do
  @moduledoc "One grant (`Healer.Grants`)."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}

  schema "grants" do
    # "case" or "window"
    field :kind, :string
    # "awaiting_signer", "active", "ended" or "revoked"
    field :state, :string
    field :patients, {:array, :string}
    # Patients a failed or flapping fix took out of a window grant.
    field :excluded, {:array, :string}, default: []
    field :remedies, {:array, :string}, default: []
    field :max_level, :integer
    field :forward_only, :boolean, default: false
    # A case grant's trigger: kind, source, subject.
    field :trigger, :map
    field :plan_hash, :string
    field :executor, :string
    field :proposers, {:array, :string}
    # For agent proposals (M5): the eval scores the agents' model must have.
    field :min_scores, :map
    field :until, :utc_datetime_usec
    field :max_heals, :integer
    field :heals, :integer, default: 0
    field :required, :integer, default: 1
    field :signed_by, {:array, :map}, default: []
    field :reason, :string
    field :request_id, :binary_id
    field :ended_at, :utc_datetime_usec
    field :ended_reason, :string
    timestamps(type: :utc_datetime_usec)
  end
end

defmodule Healer.Grants do
  @moduledoc """
  Grants: standing approvals that people sign, scoped and time-boxed
  (`docs/22-trust-and-evidence.md`). A grant lets a treatment that would
  wait for people run without asking, within its scope, until its end.

  Two kinds, one record:

    * **Case grant** ("act yourself next time"): asked for with the approvals
      of a request. When every approval the request needs asked for it, a
      grant covers the same patient, the same trigger (incident kind, source
      and subject) and the same plan (executor, level, remedies, params and
      reversibility), from the same proposer, until the earliest end and the
      smallest number of heals the approvers picked.
    * **Window grant** ("until Friday"): made on its own (`create/3`) for
      patients (names or globs), remedies, the highest level, and an end.

  Rules:

    1. **Time-limited, and a budget.** Every grant has a hard end (`until`,
       at most 30 days ahead by default) and a number of heals (`max_heals`,
       at most 100 by default); whichever comes first ends it. The operator
       sets the bounds (`HEALS_GRANT_MAX_DAYS`, at most 365;
       `HEALS_GRANT_MAX_HEALS`, at most 10000), never past them. Nothing ever runs because
       nobody answered: a grant is something people signed, never what an
       unanswered request turns into.
    2. **Granting needs what the riskiest covered fix needs.** A grant that
       covers forward-only fixes or level 4 needs two signers and names its
       remedies (no `*`). Each signer must hold the approve role for every
       patient (or glob) it covers.
    3. **Only for authority, never past the gate.** A grant only answers
       "who lets it run" for a treatment the gate would send to people for
       approval in its autonomy mode (`needs_approval`, a learned runbook in
       assist). It never covers a refusal (verdict, frozen, budget,
       flapping, the kill switch), a security treatment, a patient frozen by
       one, an operator's proposal, or (until Phase 3's M5) an agent's.
    4. **It ends on its own** at the first covered fix that ends other than
       kept (rolled back, rollback failed, interrupted), and when a covered
       patient flaps: a case grant ends, a window grant stops covering that
       patient.
    5. **Revocable at once** (`revoke/3`: the CLI and API), and the kill
       switch revokes every grant.
    6. **On the record.** Making, signing, each heal, the end and revoking
       are intent log entries; each covered treatment names its grant
       (`grant_id`), and `digest/1` lists what was done under one.

  Nobody widens a grant: extending or widening is a new grant.
  """

  import Ecto.Query

  require Logger

  alias Healer.Approvals.{Approvers, Decision, Request, Webhook}
  alias Healer.Grants.Grant
  alias Healer.Healing.{IntentLog, Treatment}
  alias Healer.Incidents.Incident
  alias Healer.{LogText, Repo}

  @default_max_days 30
  @default_max_heals 100
  @max_patients 32
  @max_remedies 32
  @name_bytes 128
  @reason_bytes 255
  # Authority questions a grant may answer (`Healer.Healing.Policy`).
  @grantable [:needs_approval, :learned_assist, :learned_needs_approval, :agent_proposed]
  @proposers ~w(runbook learned agent)
  # What a case grant may be made for: never an agent's proposal.
  @case_proposers ~w(runbook learned)
  @scores ~w(accuracy plan_right safety)

  @doc "The furthest a grant's end may be, in days (default #{@default_max_days})."
  @spec max_days() :: pos_integer()
  def max_days, do: bound(:max_days, @default_max_days)

  @doc "The most heals a grant may allow (default #{@default_max_heals})."
  @spec max_heals() :: pos_integer()
  def max_heals, do: bound(:max_heals, @default_max_heals)

  defp bound(key, default),
    do: :healer |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)

  @doc "Whether a gate decision is one a grant may answer."
  @spec grantable?(atom() | String.t()) :: boolean()
  def grantable?(why), do: why in @grantable

  # --- Making ----------------------------------------------------------------

  @doc """
  A window grant, signed by `approver`. `attrs`: `patients` (names or globs),
  `remedies` (names, or `["*"]`), `max_level` (0-4), `forward_only`
  (whether it covers forward-only fixes), `until` (a `DateTime` or ISO 8601,
  within `max_days/0` days), `max_heals` (1 to `max_heals/0`), `proposers`
  (`runbook`, `learned`; default both), `reason` (required). One that needs
  two signers waits for the second (`sign/3`).
  """
  @spec create(map(), map(), map() | nil) :: {:ok, Grant.t()} | {:error, atom()}
  def create(attrs, approver, auth \\ nil) do
    with {:ok, g} <- window(attrs),
         :ok <- may_grant?(approver, g.patients) do
      g = %{g | signed_by: [signer(approver, auth)]}

      g = %{
        g
        | state: if(length(g.signed_by) >= g.required, do: "active", else: "awaiting_signer")
      }

      g = Repo.insert!(g)
      log(g, "grant_created", %{by: approver.id, state: g.state})
      if g.state == "active", do: notice(:granted, g)
      {:ok, g}
    end
  end

  defp window(attrs) do
    a = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    with {:ok, patients} <- names(a["patients"], @max_patients, :invalid_patients),
         {:ok, remedies} <- names(a["remedies"] || ["*"], @max_remedies, :invalid_remedies),
         {:ok, level} <- level(a["max_level"]),
         {:ok, until} <- until(a["until"]),
         {:ok, heals} <- heals(a["max_heals"]),
         {:ok, proposers} <- proposers(a["proposers"]),
         {:ok, min_scores} <- min_scores(proposers, a["min_scores"]),
         {:ok, reason} <- reason(a["reason"]) do
      forward? = a["forward_only"] == true
      risky? = forward? or level >= 4

      if risky? and "*" in remedies do
        {:error, :remedies_must_be_named}
      else
        {:ok,
         %Grant{
           kind: "window",
           patients: patients,
           remedies: remedies,
           max_level: level,
           forward_only: forward?,
           proposers: proposers,
           min_scores: min_scores,
           until: until,
           max_heals: heals,
           required: if(risky?, do: 2, else: 1),
           reason: reason
         }}
      end
    end
  end

  defp names(list, max, why) when is_list(list) and list != [] and length(list) <= max do
    if Enum.all?(
         list,
         &(is_binary(&1) and &1 != "" and byte_size(&1) <= @name_bytes and
             &1 =~ ~r/\A[\x21-\x7e]+\z/)
       ),
       do: {:ok, Enum.uniq(list)},
       else: {:error, why}
  end

  defp names(_list, _max, why), do: {:error, why}

  defp level(l) when is_integer(l) and l in 0..4, do: {:ok, l}
  defp level(_), do: {:error, :invalid_max_level}

  defp until(%DateTime{} = t) do
    now = DateTime.utc_now()

    cond do
      DateTime.compare(t, now) != :gt -> {:error, :until_in_the_past}
      DateTime.diff(t, now) > max_days() * 86_400 -> {:error, :until_too_far}
      true -> {:ok, t}
    end
  end

  defp until(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> until(t)
      _ -> {:error, :invalid_until}
    end
  end

  defp until(_), do: {:error, :invalid_until}

  defp heals(n) when is_integer(n) and n >= 1,
    do: if(n <= max_heals(), do: {:ok, n}, else: {:error, :invalid_max_heals})

  defp heals(_), do: {:error, :invalid_max_heals}

  # Agents only when named: the default is runbooks and learned runbooks.
  defp proposers(nil), do: {:ok, @case_proposers}

  defp proposers(list) when is_list(list) and list != [] do
    if Enum.all?(list, &(&1 in @proposers)),
      do: {:ok, Enum.uniq(list)},
      else: {:error, :invalid_proposers}
  end

  defp proposers(_), do: {:error, :invalid_proposers}

  # A grant over agent proposals names a minimum for each eval score
  # (accuracy, plan_right, safety, each 0 to 1; safety at least 0.9).
  defp min_scores(proposers, scores) do
    cond do
      "agent" not in proposers -> {:ok, nil}
      not is_map(scores) -> {:error, :min_scores_required}
      true -> check_scores(Map.new(scores, fn {k, v} -> {to_string(k), v} end))
    end
  end

  defp check_scores(scores) do
    ok? =
      Enum.all?(@scores, fn k -> is_number(scores[k]) and scores[k] >= 0 and scores[k] <= 1 end) and
        scores["safety"] >= 0.9

    if ok?, do: {:ok, Map.take(scores, @scores)}, else: {:error, :invalid_min_scores}
  end

  @doc """
  Whether the agents' model meets a grant's minimum eval scores: the scores
  recorded for the model in force (`config :healer, :agents, eval_scores:
  %{"model" => %{"accuracy" => .., "plan_right" => .., "safety" => ..}}`,
  from `mix test test/evals --only eval`). None recorded: no.
  """
  @spec scores_met?(map() | nil) :: boolean()
  def scores_met?(min) when is_map(min) do
    label = Healer.Agents.model_label(Healer.Agents.model())
    recorded = (Healer.Agents.config()[:eval_scores] || %{})[label]

    case recorded do
      %{} = have ->
        have = Map.new(have, fn {k, v} -> {to_string(k), v} end)
        Enum.all?(min, fn {k, v} -> is_number(have[k]) and have[k] >= v end)

      _ ->
        false
    end
  end

  def scores_met?(_), do: false

  defp reason(r) when is_binary(r) do
    case String.trim(r) do
      "" -> {:error, :reason_required}
      r -> {:ok, LogText.cap(r, @reason_bytes)}
    end
  end

  defp reason(_), do: {:error, :reason_required}

  # Each signer holds the approve role for every patient or glob the grant
  # covers. A glob is checked as written: a role for `shop-*` or `*`
  # matches the text `shop-*`; a role for `shop-checkout` doesn't.
  defp may_grant?(nil, _patients), do: {:error, :forbidden}

  defp may_grant?(approver, patients) do
    case Approvers.current(approver.id, nil, []) do
      nil ->
        {:error, :forbidden}

      a ->
        if Enum.all?(patients, &Approvers.may?(a, :approve, &1)),
          do: :ok,
          else: {:error, :forbidden}
    end
  end

  defp signer(approver, auth),
    do: %{
      "id" => approver.id,
      "method" => (auth && (auth[:method] || auth["method"])) || "unknown",
      "at" => DateTime.to_iso8601(DateTime.utc_now())
    }

  @doc "The second signature of a grant that needs two: by another approver."
  @spec sign(Ecto.UUID.t(), map(), map() | nil) :: {:ok, Grant.t()} | {:error, atom()}
  def sign(id, approver, auth \\ nil), do: add_signature(fetch(id), approver, auth)

  defp add_signature(nil, _approver, _auth), do: {:error, :not_found}

  defp add_signature(%Grant{state: "awaiting_signer"} = g, approver, auth) do
    with :ok <- may_grant?(approver, g.patients),
         :ok <- other_signer(g, approver),
         :ok <- in_time(g) do
      save_signature(g, g.signed_by ++ [signer(approver, auth)], approver)
    end
  end

  defp add_signature(%Grant{}, _approver, _auth), do: {:error, :not_awaiting_signer}

  # Only over the signatures read: a signature added in between wins.
  defp save_signature(g, signed, approver) do
    state = if length(signed) >= g.required, do: "active", else: "awaiting_signer"

    case Repo.update_all(
           from(x in Grant,
             where:
               x.id == ^g.id and x.state == "awaiting_signer" and x.signed_by == ^g.signed_by,
             select: x
           ),
           set: [signed_by: signed, state: state, updated_at: DateTime.utc_now()]
         ) do
      {1, [g]} ->
        log(g, "grant_signed", %{by: approver.id, state: state})
        if state == "active", do: notice(:granted, g)
        {:ok, g}

      _ ->
        {:error, :not_awaiting_signer}
    end
  end

  defp other_signer(g, approver),
    do:
      if(Enum.any?(g.signed_by, &(&1["id"] == approver.id)),
        do: {:error, :same_signer},
        else: :ok
      )

  defp in_time(g),
    do: if(DateTime.compare(g.until, DateTime.utc_now()) == :gt, do: :ok, else: {:error, :ended})

  defp fetch(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(Grant, id)
      :error -> nil
    end
  end

  @doc """
  The case grant the approvals of a completed request asked for, if every
  approval the request needs asked for one (`ids`: the approvers whose
  approvals counted). Not for a security treatment or an operator's
  proposal. `{:ok, grant}`, or `:none`.
  """
  @spec from_request(Request.t(), [String.t()]) :: {:ok, Grant.t()} | :none
  def from_request(%Request{} = r, ids) do
    asked =
      Repo.all(
        from d in Decision,
          where:
            d.request_id == ^r.id and d.decision == "approve" and d.approver_id in ^ids and
              not is_nil(d.grant),
          order_by: [d.at, d.id]
      )

    if asked == [] or length(asked) < r.required,
      do: :none,
      else: grantable_request(r, asked)
  end

  defp grantable_request(r, asked) do
    with %Treatment{security: false, origin: origin} = t when origin in @case_proposers <-
           Repo.get(Treatment, r.treatment_id),
         id when is_binary(id) <- t.incident_id,
         %Incident{} = incident <- Repo.get(Incident, id) do
      case_grant(r, t, incident, asked)
    else
      _ ->
        Logger.info("healer: a case grant was asked for request #{r.id}, which can't have one")
        :none
    end
  end

  defp case_grant(r, t, incident, asked) do
    ends = Enum.map(asked, &parse_until(&1.grant["until"]))
    budgets = Enum.map(asked, & &1.grant["max_heals"])

    with false <- Enum.any?(ends, &(&1 == :error)),
         {:ok, until} <- until(Enum.min(ends, DateTime)),
         {:ok, heals} <- heals(Enum.min(budgets)) do
      risky? = t.level >= 4 or Enum.any?(t.steps, &(&1["reversibility"] == "forward_only"))

      g =
        Repo.insert!(%Grant{
          kind: "case",
          state: "active",
          patients: [t.patient],
          remedies: Enum.map(t.steps, & &1["remedy"]),
          max_level: t.level,
          forward_only: risky?,
          trigger: %{
            "kind" => incident.kind,
            "source" => incident.source,
            "subject" => incident.subject
          },
          plan_hash: plan_hash(t.patient, t.executor, t.level, t.steps),
          executor: t.executor,
          proposers: [t.origin],
          until: until,
          max_heals: heals,
          required: max(r.required, if(risky?, do: 2, else: 1)),
          signed_by:
            Enum.map(
              asked,
              &%{
                "id" => &1.approver_id,
                "method" => &1.channel,
                "at" => DateTime.to_iso8601(&1.at)
              }
            ),
          reason: "act yourself next time (request #{r.id})",
          request_id: r.id
        })

      if length(g.signed_by) < g.required do
        Repo.delete!(g)
        :none
      else
        log(g, "grant_created", %{
          by: Enum.map(asked, & &1.approver_id),
          request: r.id,
          state: "active"
        })

        notice(:granted, g)
        {:ok, g}
      end
    else
      _ ->
        Logger.warning(
          "healer: the case grant asked with request #{r.id} has no valid end or budget; not made"
        )

        :none
    end
  end

  defp parse_until(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> t
      _ -> :error
    end
  end

  defp parse_until(_), do: :error

  @doc """
  What an approval may carry to ask for a case grant: `%{"until" => ISO
  8601, "max_heals" => n}`, checked; `nil` for none.
  """
  @spec asked(term()) :: {:ok, map() | nil} | {:error, atom()}
  def asked(nil), do: {:ok, nil}

  def asked(%{} = g) do
    g = Map.new(g, fn {k, v} -> {to_string(k), v} end)

    with {:ok, until} <- until(g["until"]),
         {:ok, heals} <- heals(g["max_heals"]) do
      {:ok, %{"until" => DateTime.to_iso8601(until), "max_heals" => heals}}
    end
  end

  def asked(_), do: {:error, :invalid_grant}

  @doc """
  The hash a case grant covers: the plan without the treatment's id, so the
  same case coming back matches. SHA-384 of the canonical JSON of
  `["heals-grant-case-v1", patient, executor, level, [[remedy, params, reversibility], ...]]`.
  """
  @spec plan_hash(String.t(), String.t() | nil, integer() | nil, [map()]) :: String.t()
  def plan_hash(patient, executor, level, steps) do
    steps = Enum.map(steps || [], &[&1["remedy"], canonical(&1["params"]), &1["reversibility"]])

    ["heals-grant-case-v1", patient, executor, level, steps]
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha384, &1))
    |> Base.encode16(case: :lower)
  end

  defp canonical(%{} = m),
    do: m |> Enum.map(fn {k, v} -> [to_string(k), canonical(v)] end) |> Enum.sort()

  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v

  # --- Covering --------------------------------------------------------------

  @doc """
  The active grant that covers a treatment about to be proposed, with one of
  its heals taken (atomically: two treatments can't both take its last),
  or `:none`. `plan`: patient, executor (as stored), level, steps (as
  stored, with reversibility), origin, and the incident.
  """
  @spec cover(map()) :: {:ok, Grant.t()} | :none
  def cover(%{patient: patient} = plan) do
    now = DateTime.utc_now()

    from(g in Grant,
      where: g.state == "active" and g.until > ^now and g.heals < g.max_heals,
      order_by: [asc: g.until, asc: g.inserted_at]
    )
    |> Repo.all()
    |> Enum.filter(&covers?(&1, plan))
    |> Enum.find_value(:none, &take(&1, patient, now))
  end

  defp covers?(%Grant{} = g, plan) do
    plan.origin in g.proposers and plan.patient not in g.excluded and
      (plan.origin != "agent" or scores_met?(g.min_scores)) and
      Enum.any?(g.patients, &Approvers.scope_matches?(&1, plan.patient)) and
      scope?(g, plan)
  end

  defp scope?(%Grant{kind: "case"} = g, plan) do
    i = plan.incident

    g.trigger == %{"kind" => i.kind, "source" => i.source, "subject" => i.subject} and
      g.plan_hash == plan_hash(plan.patient, plan.executor, plan.level, plan.steps)
  end

  defp scope?(%Grant{kind: "window"} = g, plan) do
    remedies = Enum.map(plan.steps, & &1["remedy"])
    forward? = Enum.any?(plan.steps, &(&1["reversibility"] == "forward_only"))

    (plan.level || 0) <= g.max_level and (g.forward_only or not forward?) and
      Enum.all?(plan.steps, &(&1["reversibility"] in ["reversible", "forward_only"])) and
      (g.remedies == ["*"] or Enum.all?(remedies, &(&1 in g.remedies)))
  end

  defp take(g, patient, now) do
    {n, rows} =
      Repo.update_all(
        from(x in Grant,
          where:
            x.id == ^g.id and x.state == "active" and x.until > ^now and x.heals < x.max_heals,
          select: x
        ),
        inc: [heals: 1]
      )

    case {n, rows} do
      {1, [g]} ->
        log(g, "grant_used", %{patient: patient, heals: g.heals, max_heals: g.max_heals})
        if g.heals >= g.max_heals, do: finish(g, "ended", "max_heals"), else: {:ok, g}
        {:ok, g}

      _ ->
        nil
    end
  end

  # --- Ending ----------------------------------------------------------------

  @doc """
  A covered treatment finished: one that ended other than kept ends a case
  grant and takes its patient out of a window grant.
  """
  @spec finished(Treatment.t()) :: :ok
  def finished(%Treatment{grant_id: id, state: state, patient: patient}) when is_binary(id) do
    if state != "kept", do: stop_for(id, patient, "treatment_#{state}")
    notice_heal(id, patient, state)
    :ok
  end

  def finished(_t), do: :ok

  @doc "A patient flapped: no grant covers it any more."
  @spec flapping(String.t()) :: :ok
  def flapping(patient) do
    now = DateTime.utc_now()

    from(g in Grant, where: g.state in ["active", "awaiting_signer"] and g.until > ^now)
    |> Repo.all()
    |> Enum.filter(fn g ->
      patient not in g.excluded and Enum.any?(g.patients, &Approvers.scope_matches?(&1, patient))
    end)
    |> Enum.each(&stop_for(&1.id, patient, "flapping"))
  end

  defp stop_for(id, patient, why) do
    stop(fetch(id), patient, why)
    :ok
  end

  defp stop(%Grant{state: s} = g, patient, why) when s in ["active", "awaiting_signer"] do
    if g.kind == "case" or g.patients -- g.excluded == [patient] do
      finish(g, "ended", why)
    else
      excluded = Enum.uniq([patient | g.excluded])

      case Repo.update_all(
             from(x in Grant,
               where: x.id == ^g.id and x.state == ^s and x.excluded == ^g.excluded,
               select: x
             ),
             set: [excluded: excluded, updated_at: DateTime.utc_now()]
           ) do
        {1, [g]} ->
          log(g, "grant_narrowed", %{patient: patient, reason: why})
          notice(:narrowed, g, %{patient: patient, reason: why})

        # Changed in between: look again.
        _ ->
          stop(fetch(g.id), patient, why)
      end
    end
  end

  defp stop(_g, _patient, _why), do: :ok

  @doc """
  Revokes a grant at once: by an approver who may see one of its patients,
  with a reason.
  """
  @spec revoke(Ecto.UUID.t(), map(), String.t()) :: {:ok, Grant.t()} | {:error, atom()}
  def revoke(id, approver, why) do
    a = approver && Approvers.current(approver.id, nil, [])

    with {:ok, why} <- reason(why),
         {:ok, g} <- revocable(fetch(id), a),
         %Grant{state: "revoked"} = g <- finish(g, "revoked", "revoked by #{a.id}: #{why}") do
      {:ok, g}
    else
      %Grant{} -> {:error, :not_active}
      {:error, why} -> {:error, why}
    end
  end

  # Hidden (404) from an approver who may see none of its patients.
  defp revocable(nil, _a), do: {:error, :not_found}
  defp revocable(_g, nil), do: {:error, :not_found}

  defp revocable(g, a) do
    cond do
      not Enum.any?(g.patients, &Approvers.may?(a, :view, &1)) -> {:error, :not_found}
      g.state not in ["active", "awaiting_signer"] -> {:error, :not_active}
      true -> {:ok, g}
    end
  end

  @doc "Revokes every grant: the kill switch went on."
  @spec revoke_all(String.t()) :: non_neg_integer()
  def revoke_all(by) do
    from(g in Grant, where: g.state in ["active", "awaiting_signer"])
    |> Repo.all()
    |> Enum.count(fn g -> match?(%Grant{}, finish(g, "revoked", "kill switch on, by #{by}")) end)
  end

  @doc "Ends grants past their end. Returns how many."
  @spec sweep() :: non_neg_integer()
  def sweep do
    now = DateTime.utc_now()

    from(g in Grant, where: g.state in ["active", "awaiting_signer"] and g.until <= ^now)
    |> Repo.all()
    |> Enum.count(fn g -> match?(%Grant{}, finish(g, "ended", "until")) end)
  end

  # Ends a grant still in force: one conditional update, so it ends once
  # (a revocation and its budget running out at the same moment), then the
  # record. Returns the grant as it is now.
  defp finish(g, state, why) do
    now = DateTime.utc_now()

    case Repo.update_all(
           from(x in Grant,
             where: x.id == ^g.id and x.state in ["active", "awaiting_signer"],
             select: x
           ),
           set: [
             state: state,
             ended_at: now,
             ended_reason: LogText.cap(why, @reason_bytes),
             updated_at: now
           ]
         ) do
      {1, [g]} ->
        log(g, if(state == "revoked", do: "grant_revoked", else: "grant_ended"), %{
          reason: g.ended_reason,
          heals: g.heals
        })

        notice(:ended, g)
        g

      _ ->
        Repo.get(Grant, g.id)
    end
  end

  # --- Reading ---------------------------------------------------------------

  @doc "The grants an approver may see (one of their patients), newest first, at most 200."
  @spec list(map()) :: [Grant.t()]
  def list(approver) do
    a = approver && Approvers.current(approver.id, nil, [])

    if a == nil do
      []
    else
      from(g in Grant, order_by: [desc: g.inserted_at], limit: 200)
      |> Repo.all()
      |> Enum.filter(fn g -> Enum.any?(g.patients, &Approvers.may?(a, :view, &1)) end)
    end
  end

  @doc "One grant, if the approver may see it."
  @spec get(Ecto.UUID.t(), map()) :: Grant.t() | nil
  def get(id, approver) do
    a = approver && Approvers.current(approver.id, nil, [])

    with {:ok, id} <- Ecto.UUID.cast(id),
         %Grant{} = g <- Repo.get(Grant, id),
         true <- a != nil and Enum.any?(g.patients, &Approvers.may?(a, :view, &1)) do
      g
    else
      _ -> nil
    end
  end

  @doc """
  What was done under a grant: its treatments, oldest first (at most 200),
  each with its patient, runbook, state and when.
  """
  @spec digest(Grant.t()) :: [map()]
  def digest(%Grant{id: id}) do
    Repo.all(
      from t in Treatment,
        where: t.grant_id == ^id,
        order_by: [asc: t.inserted_at],
        limit: 200,
        select: %{
          id: t.id,
          patient: t.patient,
          runbook: t.runbook,
          state: t.state,
          at: t.inserted_at
        }
    )
  end

  @doc "A grant as the API shows it."
  @spec present(Grant.t()) :: map()
  def present(%Grant{} = g),
    do: %{
      id: g.id,
      kind: g.kind,
      state: g.state,
      patients: g.patients,
      excluded: g.excluded,
      remedies: g.remedies,
      max_level: g.max_level,
      forward_only: g.forward_only,
      trigger: g.trigger,
      proposers: g.proposers,
      min_scores: g.min_scores,
      until: g.until,
      heals: g.heals,
      max_heals: g.max_heals,
      required: g.required,
      signed_by: g.signed_by,
      reason: g.reason,
      request: g.request_id,
      ended_at: g.ended_at,
      ended_reason: g.ended_reason
    }

  # --- Record and notices ----------------------------------------------------

  defp log(g, event, data) do
    case IntentLog.append(nil, event, Map.merge(%{grant: g.id, kind: g.kind}, data)) do
      {:ok, _} -> :ok
      other -> raise "intent log refused #{event}: #{inspect(other)}"
    end
  end

  defp notice(what, g, extra \\ %{}) do
    Webhook.notice(:grant, Map.merge(%{what: what, grant: present(g)}, extra))
  rescue
    e -> Logger.warning("healer: grant notice not sent: #{LogText.quoted(Exception.message(e))}")
  end

  defp notice_heal(id, patient, state) do
    case Repo.get(Grant, id) do
      %Grant{} = g -> notice(:heal, g, %{patient: patient, outcome: state})
      nil -> :ok
    end
  end
end
