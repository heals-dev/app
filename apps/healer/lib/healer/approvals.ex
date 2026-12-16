defmodule Healer.Approvals do
  @moduledoc """
  Approval requests: a treatment the policy gate sent to people
  (`awaiting_approval` or `suggested`) waits here until enough of them agree,
  one of them says no, the request expires, or the plan changes.

  The rules, whatever the channel (`Healer.Approvals.Channel`):

    * **Exact steps.** A request is bound to a SHA-384 hash of the
      treatment's id, patient, executor, level and steps (remedy, params,
      reversibility): `steps_hash/1`. An answer that names another hash is
      refused (`:stale_steps`); a treatment whose steps no longer match, or
      whose runbook now gives another plan (changed or retired), voids the
      request (`void`), and a still-degraded patient gets a fresh proposal.
    * **Distinct people.** `required` approvals from distinct approvers, each
      with the `approve` role for the patient. The proposer can't approve
      their own proposal, and nobody counts twice. Any approver with a role
      for the patient may deny, with a reason, also after approving it;
      one denial ends the request.
    * **Relayed answers** (a webhook callback) count, but a request that
      needs two or more approvals needs at least one from an approver signed
      in to the healer itself (API token or IEx).
    * **Nothing applies because nobody answered.** A request past its expiry
      is `expired` and its treatment never runs; a later proposal, under the
      usual cooldown and budgets, starts again.
    * **Audited first.** Every answer and state change is written to the
      intent log before it takes effect.
    * **Bounded.** At most `max_pending_per_patient` (20, counted per
      patient and executor, and apart for treatments a person proposed, so
      a patient's own app can't fill the room an operator probe's or a
      person's treatment of it needs),
      `max_pending_per_principal` (200: requests charged to one sender, the
      one whose signals the runbook acts on, so a sender that reports for
      many patients can't fill the queue for everyone; a contract breach is
      charged to the probe that will act, and counts per patient only when
      there is none) and `max_pending_total` (1000) pending requests; past
      that a treatment that needs people is denied (`approval_queue_full`).
      The first two are shared fairly (`Healer.FairShare`): past one, a
      request is still opened for a sender (within the patient's share) or
      a patient (within the principal's) holding less than the share
      divided by the number holding requests, up to twice the share.
    * **Approvers who still may.** An approval counts only while its
      approver is enabled, not revoked, and still holds the `approve` role
      for the patient: one revoked, disabled or stripped of the role after
      answering no longer counts toward the request. Nor does one given
      before the approver's last revocation (`save` doesn't bring it back),
      or with a credential revoked since (a personal token replaced by a
      new one): `Approvers.approval_holds?/4`. A relayed approval counts
      only while the approver still lists its webhook in `relays`, the
      webhook channel is on, and the webhook is still loaded with a
      callback secret and `patients` that cover the request's patient.

  How many approvals, and the expiry, are set per patient and by level and
  reversibility:

      config :healer, :approvals,
        expiry_ms: 30 * 60_000,
        required: [reversible: 1, forward_only: 2, level_4: 2],
        patients: [{"payments/*", [required: [reversible: 2], expiry_ms: 10 * 60_000]}]

  The first `patients` glob that covers the patient wins. Counts are 1 to 5.

  The decisions themselves are made in `Healer.Healing` (one process), which
  re-runs the policy gate's checks before the last approval starts a
  treatment.
  """

  import Ecto.Query

  alias Healer.Approvals.{Approvers, Channel, Decision, Request, Webhook}
  alias Healer.FairShare
  alias Healer.Healing
  alias Healer.Healing.{Health, IntentEntry, IntentLog, Runbooks, Treatment}
  alias Healer.Incidents.Incident
  alias Healer.Learning.Library
  alias Healer.LogText
  alias Healer.Repo

  @waiting ~w(awaiting_approval suggested)
  @defaults [reversible: 1, forward_only: 2, level_4: 2]
  @expiry_ms 30 * 60_000
  @max_required 5
  @reason_bytes 500
  @text_bytes 255
  # Pending requests one listing returns.
  @listed 200
  @timeline 100

  @doc "Treatment states that wait for people."
  @spec waiting_states() :: [String.t()]
  def waiting_states, do: @waiting

  # --- Requirements ---------------------------------------------------------

  @doc """
  How many distinct approvals a treatment needs, and how long its request
  stays open: `{required, expiry_ms}`.
  """
  @spec requirement(String.t(), non_neg_integer(), boolean()) :: {pos_integer(), pos_integer()}
  def requirement(patient, level, reversible?) do
    patient_cfg =
      Enum.find_value(cfg(:patients, []), [], fn {glob, opts} ->
        if Approvers.scope_matches?(glob, patient), do: opts
      end)

    counts =
      @defaults
      |> Keyword.merge(cfg(:required, []))
      |> Keyword.merge(patient_cfg[:required] || [])

    needed =
      [
        counts[:reversible],
        if(reversible?, do: 0, else: counts[:forward_only]),
        if(level >= 4, do: counts[:level_4], else: 0)
      ]
      |> Enum.max()

    expiry = patient_cfg[:expiry_ms] || cfg(:expiry_ms, @expiry_ms)
    {clamp(needed), max(expiry, 1_000)}
  end

  defp clamp(n) when is_integer(n), do: n |> max(1) |> min(@max_required)
  defp clamp(_n), do: 1

  # --- Steps hash -----------------------------------------------------------

  @doc """
  The hash an approval is bound to: SHA-384 (lowercase hex) of the canonical
  JSON of `["heals-approval-v1", treatment id, patient, executor, level,
  [[remedy, params, reversibility], ...]]`, with map keys sorted.
  """
  @spec steps_hash(Treatment.t()) :: String.t()
  def steps_hash(%Treatment{} = t) do
    steps = Enum.map(t.steps || [], &[&1["remedy"], canonical(&1["params"]), &1["reversibility"]])

    ["heals-approval-v1", t.id, t.patient, t.executor, t.level, steps]
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha384, &1))
    |> Base.encode16(case: :lower)
  end

  defp canonical(%{} = m),
    do: m |> Enum.map(fn {k, v} -> [to_string(k), canonical(v)] end) |> Enum.sort()

  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v

  # --- Opening --------------------------------------------------------------

  @doc """
  Opens the request for a treatment waiting for people, with what every
  channel shows. `descriptors` are the bound session's remedy descriptors by
  name (for each step's level and blast radius), when known.
  """
  @spec open(Treatment.t(), Incident.t() | nil, map()) ::
          {:ok, Request.t()} | {:error, :full | :not_waiting}
  def open(%Treatment{state: state} = t, incident, descriptors \\ %{}, verdict \\ nil) do
    if state in @waiting,
      do: do_open(t, incident, descriptors, verdict),
      else: {:error, :not_waiting}
  end

  defp do_open(t, incident, descriptors, verdict) do
    reversible? = Enum.all?(t.steps, &(&1["reversibility"] != "forward_only"))
    {required, expiry_ms} = requirement(t.patient, t.level || 0, reversible?)

    principal = charged(t, incident, &(not full?(t, &1)))

    if full?(t, principal) do
      {:error, :full}
    else
      id = Ecto.UUID.generate()
      hash = steps_hash(t)
      expires_at = DateTime.add(DateTime.utc_now(), expiry_ms, :millisecond)

      {:ok, _} =
        IntentLog.append(t.id, "approval_requested", %{
          request: id,
          steps_hash: hash,
          required: required,
          expires_at: DateTime.to_iso8601(expires_at)
        })

      req =
        Repo.insert!(%Request{
          id: id,
          treatment_id: t.id,
          patient: t.patient,
          incident_id: t.incident_id,
          steps_hash: hash,
          required: required,
          expires_at: expires_at,
          proposed_by: t.proposed_by,
          principal: principal,
          view: view(t, fresh(incident), descriptors, reversible?, verdict)
        })

      Channel.notify(:requested, present(req))
      {:ok, req}
    end
  end

  # The per-patient count is kept per executor too, like the proposal and
  # treatment budgets, and apart for treatments a person proposed (origin
  # "operator"): the patient's own app, flooding its queue with its own
  # runbooks' requests, must not leave no room for a treatment by the
  # operator probe (isolating that app, say) or one proposed by a person.
  # The total bound counts them all.
  #
  # Both shares follow the fair-share rule past the cap (Healer.FairShare):
  # the per-patient one between the senders charged (one sender's flood of
  # a shared executor leaves another's requests room), the per-principal
  # one between the principal's patients (patients flooding behind one
  # multi-patient probe leave its other patients room).
  defp full?(%Treatment{patient: patient, executor: executor, origin: origin}, principal) do
    pending = from(r in Request, where: r.state == "pending")

    same_executor =
      if is_nil(executor),
        do: dynamic([_r, t], is_nil(t.executor)),
        else: dynamic([_r, t], t.executor == ^executor)

    by_person? = origin == "operator"

    per_patient =
      from(r in pending,
        join: t in Treatment,
        on: t.id == r.treatment_id,
        where: r.patient == ^patient,
        where: ^same_executor,
        where: fragment("(coalesce(?, 'runbook') = 'operator')", t.origin) == ^by_person?,
        group_by: r.principal,
        select: {r.principal, count()}
      )
      |> Repo.all()
      |> Map.new()

    total = Repo.aggregate(pending, :count)

    per_principal =
      if principal in [nil, Health.contract_sender()],
        do: %{},
        else:
          from(r in pending,
            where: r.principal == ^principal,
            group_by: r.patient,
            select: {r.patient, count()}
          )
          |> Repo.all()
          |> Map.new()

    total >= cfg(:max_pending_total, 1_000) or
      not FairShare.admit?(per_patient, cfg(:max_pending_per_patient, 20), principal) or
      not FairShare.admit?(per_principal, cfg(:max_pending_per_principal, 200), patient)
  end

  # Who a request is charged to (`max_pending_per_principal`): a sender the
  # treatment's runbook allows whose signals are in the incident, not
  # whoever opened the incident first, or a sender at its cap could get
  # another sender's treatment denied by opening the incident before it.
  # Of those, the first with room (`room?`, the caller's cap check; the
  # opener first, then by first signal), so one allowed sender at its cap
  # can't hold off another allowed sender that reported the incident too;
  # when none has room, the first of them (and the caller refuses). A
  # breach of a contract (the healer's own incident) is charged to the
  # principal of the session that will act, which reported the readings.
  # Only when there is neither: the opener.
  @doc false
  def charged(t, incident, room? \\ fn _principal -> true end) do
    opener = opener(incident)
    contract? = opener == Health.contract_sender()
    allowed = if contract?, do: [], else: allowed_senders(t, incident)
    allowed = if opener in allowed, do: [opener | List.delete(allowed, opener)], else: allowed

    cond do
      contract? -> session_principal(t) || opener
      allowed != [] -> Enum.find(allowed, hd(allowed), room?)
      true -> opener
    end
  end

  defp allowed_senders(%Treatment{} = t, %Incident{id: id}) when is_binary(id) do
    who = Enum.map(t.senders || [], &Runbooks.load_executor/1)

    Repo.all(
      from e in Healer.Incidents.SignalEvent,
        where: e.incident_id == ^id,
        group_by: e.sender,
        order_by: min(e.received_at),
        limit: 64,
        select: e.sender
    )
    |> Enum.filter(fn sender -> Enum.any?(who, &Runbooks.allows?(&1, sender, t.patient)) end)
  end

  defp allowed_senders(_t, _incident), do: []

  defp session_principal(%Treatment{session_id: sid, patient: patient}) when is_binary(sid) do
    Healer.SessionRegistry
    |> Registry.lookup(patient)
    |> Enum.find_value(fn {_pid, meta} -> if meta[:session_id] == sid, do: meta[:principal] end)
  end

  defp session_principal(_t), do: nil

  # The principal whose signal opened the incident (Healer.Triage registers
  # each open incident with it), or, once closed, the first sender stored.
  defp opener(%Incident{id: id, patient: patient, fingerprint: fp}) when is_binary(id) do
    case Registry.lookup(Healer.IncidentRegistry, {patient, fp}) do
      [{_pid, principal}] when is_binary(principal) ->
        principal

      _ ->
        Repo.one(
          from e in Healer.Incidents.SignalEvent,
            where: e.incident_id == ^id,
            order_by: e.received_at,
            limit: 1,
            select: e.sender
        )
    end
  end

  defp opener(_incident), do: nil

  # What a request shows (docs/18). Never signal data, process state or
  # message contents; every peer string capped.
  # `verdict`: the gate's, when it just decided (nil: evaluated here).
  defp view(t, incident, descriptors, reversible?, verdict) do
    %{
      "incident" => incident_view(incident),
      "verdict" => %{
        "verdict" => Atom.to_string(verdict || Health.verdict(t.patient)),
        "last_failure_at" => incident && incident.last_seen_at
      },
      "steps" =>
        Enum.map(t.steps, fn st ->
          d = descriptors[st["remedy"]]

          %{
            "remedy" => st["remedy"],
            "params" => st["params"],
            "reversibility" => st["reversibility"],
            "level" => d && d.level,
            "blast_radius" => d && Atom.to_string(d.blast_radius),
            "description" => d && LogText.cap(d.description, @text_bytes)
          }
        end),
      "level" => t.level,
      "reversible" => reversible?,
      "executor" => t.executor,
      "gate" => %{"decision" => t.decision, "why" => t.reason},
      "proposer" => %{"origin" => t.origin, "runbook" => t.runbook, "by" => t.proposed_by},
      "advice" => t.advice,
      # A security incident (Healer.Healing.Security): it never runs
      # without people.
      "security" => t.security == true
    }
  end

  # The incident as stored now: the one an event carried can be a signal behind.
  defp fresh(%Incident{id: id} = i) when is_binary(id), do: Repo.get(Incident, id) || i
  defp fresh(i), do: i

  defp incident_view(nil), do: nil

  defp incident_view(%Incident{} = i) do
    %{
      "id" => i.id,
      "kind" => LogText.cap(i.kind || "", @text_bytes),
      "source" => LogText.cap(i.source || "", @text_bytes),
      "subject" => i.subject && LogText.cap(i.subject, @text_bytes),
      "severity" => i.severity,
      "signal_count" => i.signal_count,
      "first_seen_at" => i.first_seen_at,
      "last_seen_at" => i.last_seen_at
    }
  end

  # --- Reading --------------------------------------------------------------

  @doc "A request by id, or nil."
  @spec get(term()) :: Request.t() | nil
  def get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(Request, id)
      :error -> nil
    end
  end

  @doc "The request of a treatment, or nil."
  @spec for_treatment(Ecto.UUID.t()) :: Request.t() | nil
  def for_treatment(treatment_id), do: Repo.get_by(Request, treatment_id: treatment_id)

  @doc """
  Pending requests the approver may see (any role for the patient),
  optionally for one patient: at most 200, taken in turn from each patient
  (its oldest first), so one patient's flood can't push another's requests
  off the list, and listed oldest first.
  """
  @spec pending(Healer.Approvals.Approver.t(), String.t() | nil) :: [Request.t()]
  def pending(approver, patient \\ nil), do: approver |> pending_page(patient) |> elem(0)

  @doc """
  `pending/2` and how many requests the approver may see in all: more than
  listed when the list was cut.
  """
  @spec pending_page(Healer.Approvals.Approver.t(), String.t() | nil) ::
          {[Request.t()], non_neg_integer()}
  def pending_page(approver, patient \\ nil) do
    pending =
      from(r in Request, where: r.state == "pending")
      |> then(fn q -> if patient, do: where(q, [r], r.patient == ^patient), else: q end)

    counts =
      from(r in pending, group_by: r.patient, select: {r.patient, count()})
      |> Repo.all()
      |> Enum.filter(fn {p, _n} -> Approvers.may?(approver, :view, p) end)

    visible = Enum.map(counts, &elem(&1, 0))

    turns =
      from r in pending,
        where: r.patient in ^visible,
        windows: [p: [partition_by: r.patient, order_by: [r.inserted_at, r.id]]],
        select: %{id: r.id, turn: over(row_number(), :p)}

    list =
      from(r in Request,
        join: t in subquery(turns),
        on: t.id == r.id,
        order_by: [t.turn, r.inserted_at, r.id],
        limit: @listed
      )
      |> Repo.all()
      |> Enum.sort_by(& &1.inserted_at, DateTime)

    {list, Enum.sum_by(counts, &elem(&1, 1))}
  end

  @doc "The decisions on a request, in order."
  @spec decisions(Request.t()) :: [Decision.t()]
  def decisions(%Request{id: id}),
    do: Repo.all(from d in Decision, where: d.request_id == ^id, order_by: [d.at, d.id])

  @doc """
  A request as every channel shows it: its state, what it needs and has, and
  the frozen view of the treatment, plus the treatment's intent log events
  (seq, event, time: the timeline).
  """
  @spec present(Request.t()) :: map()
  def present(%Request{} = r) do
    decisions = decisions(r)
    approvals = Enum.filter(decisions, &(&1.decision == "approve"))

    Map.merge(r.view, %{
      "id" => r.id,
      "treatment_id" => r.treatment_id,
      "patient" => r.patient,
      "state" => r.state,
      "reason" => r.reason,
      "steps_hash" => r.steps_hash,
      "required" => r.required,
      "remaining" => max(r.required - length(counted(r, approvals)), 0),
      "decisions" =>
        Enum.map(decisions, fn d ->
          %{
            "approver" => d.approver_id,
            "decision" => d.decision,
            "reason" => d.reason,
            "channel" => d.channel,
            "relayed" => d.relayed,
            "at" => d.at
          }
        end),
      "expires_at" => r.expires_at,
      "created_at" => r.inserted_at,
      "timeline" =>
        Repo.all(
          from e in IntentEntry,
            where: e.treatment_id == ^r.treatment_id,
            order_by: e.seq,
            limit: @timeline,
            select: %{"seq" => e.seq, "event" => e.event, "at" => e.at}
        )
    })
  end

  # --- Deciding (called from Healer.Healing, one process) -----------------

  @doc false
  # Whether an answer may count. :ok, :expired, {:void, why} or {:error, why}.
  @spec check(Request.t(), Treatment.t(), Channel.answer()) ::
          :ok | :expired | {:void, String.t()} | {:error, term()}
  def check(%Request{} = r, %Treatment{} = t, answer) do
    with :ok <- still_open(r, t), do: may_answer(r, answer)
  end

  @doc false
  # The request itself: pending, in time, and still for the same plan.
  # :ok, :expired, {:void, why} or {:error, {:not_pending, state}}.
  def still_open(r, t) do
    cond do
      r.state != "pending" -> {:error, {:not_pending, r.state}}
      DateTime.compare(DateTime.utc_now(), r.expires_at) != :lt -> :expired
      (why = changed(r, t)) != nil -> {:void, why}
      true -> :ok
    end
  end

  # The person and their answer.
  #
  # The approver is read again here, not taken from the answer: the answer
  # was authenticated before its body arrived, which a client can delay, so
  # an approver disabled, revoked or stripped of the role meanwhile (or whose
  # token was revoked) must not count.
  defp may_answer(r, answer) do
    a = Approvers.current(answer.approver.id, answer[:auth], answer[:extra_roles] || [])
    approve? = answer.decision == :approve

    with :ok <-
           rule(
             a != nil and in_scope?(answer, r.patient) and
               Approvers.may?(a, answer.decision, r.patient),
             :forbidden
           ),
         :ok <- rule(answer.steps_hash in [nil, r.steps_hash], :stale_steps),
         :ok <- rule(not (approve? and a.id == r.proposed_by), :self_approval),
         :ok <- rule(not decided?(r, a.id, answer.decision), :already_decided),
         :ok <- rule(approve? or not blank?(answer.reason), :reason_required) do
      rule(not too_many_relayed?(r, answer), :needs_direct_approver)
    end
  end

  defp rule(true, _why), do: :ok
  defp rule(false, why), do: {:error, why}

  defp in_scope?(%{scopes: scopes}, patient) when is_list(scopes),
    do: Enum.any?(scopes, &Approvers.scope_matches?(&1, patient))

  defp in_scope?(_answer, _patient), do: true

  defp blank?(s), do: not is_binary(s) or String.trim(s) == ""

  # Nobody approves twice, but an approver who approved (or in whose name
  # someone did, with a stolen token) may still deny: any approver with a
  # role for the patient may, and one denial ends the request.
  defp decided?(r, approver_id, decision) do
    q = from d in Decision, where: d.request_id == ^r.id and d.approver_id == ^approver_id
    q = if decision == :deny, do: where(q, [d], d.decision == "deny"), else: q
    Repo.exists?(q)
  end

  # With two or more approvals needed, at most required - 1 may be relayed.
  defp too_many_relayed?(r, %{decision: :approve, relayed: true}) when r.required >= 2 do
    relayed = r |> approvals() |> Enum.count(& &1.relayed)

    relayed + 1 > r.required - 1
  end

  defp too_many_relayed?(_r, _answer), do: false

  @doc false
  # Approvals still needed before this one.
  @spec remaining(Request.t()) :: non_neg_integer()
  def remaining(r), do: max(r.required - length(approvals(r)), 0)

  # The approvals that count now: their approvers still enabled, not
  # revoked, and holding the approve role for the patient; a relayed one
  # only while its webhook still may relay for the approver.
  defp approvals(r) do
    approvals =
      Repo.all(
        from d in Decision,
          where: d.request_id == ^r.id and d.decision == "approve",
          order_by: [d.at, d.id]
      )

    counted(r, approvals)
  end

  defp counted(r, approvals) do
    Enum.filter(approvals, fn d ->
      case Approvers.unrevoked(d.approver_id) do
        nil ->
          false

        a ->
          Approvers.may?(a, :approve, r.patient) and
            Approvers.approval_holds?(a, d.credential, d.at, d.channel) and relay_holds?(a, r, d)
      end
    end)
  end

  # A relayed approval rests on the webhook it came through, which the
  # approver's `relays`, the `channels` setting and the loaded webhooks allow
  # now, not only when the callback arrived: a webhook the operator withdrew
  # (removed from the config, its callback secret taken away, or its
  # `patients` narrowed past the request's patient) no longer counts.
  defp relay_holds?(a, r, %Decision{relayed: true, channel: "webhook:" <> id}) do
    id in a.relays and
      case Webhook.answering(id) do
        %{callback_secret: secret, patients: scopes} when is_binary(secret) ->
          Enum.any?(scopes, &Approvers.scope_matches?(&1, r.patient))

        _ ->
          false
      end
  end

  defp relay_holds?(_a, _r, %Decision{relayed: true}), do: false
  defp relay_holds?(_a, _r, _d), do: true

  @doc false
  # One approval that doesn't complete the request.
  def record_approval(%Request{} = r, answer) do
    log_and_insert(r, answer, "approval")
    remaining = remaining(r)
    Channel.notify(:updated, present(r))
    {:ok, %{state: "pending", remaining: remaining}}
  end

  @doc false
  # The approval that completes the request: written before the caller
  # starts the treatment.
  def record_final(%Request{} = r, answer) do
    log_and_insert(r, answer, "approval")
    complete(r, answer.channel)
  end

  @doc false
  # The request is approved: written before the caller starts the treatment.
  # `channel` is the one the last approval came through.
  def complete(%Request{} = r, channel) do
    ids = r |> approvals() |> Enum.map(& &1.approver_id)

    {:ok, _} =
      IntentLog.append(r.treatment_id, "approved", %{
        request: r.id,
        by: Enum.join(ids, ", "),
        approvers: ids,
        channel: channel,
        steps_hash: r.steps_hash
      })

    r = finish(r, "approved", nil)
    Channel.notify(:updated, present(r))

    case Healer.Grants.from_request(r, ids) do
      {:ok, g} -> {:ok, %{state: "approved", remaining: 0, grant: g.id}}
      :none -> {:ok, %{state: "approved", remaining: 0}}
    end
  end

  # --- Queued approvals -----------------------------------------------------

  @max_queued 3

  @doc """
  How many fully approved requests may wait at once per patient for its
  executor to be free (`max_queued_per_patient`, default #{@max_queued}).
  """
  @spec max_queued() :: pos_integer()
  def max_queued, do: max(cfg(:max_queued_per_patient, @max_queued), 1)

  @doc false
  # The approval that completes a request while the patient has another
  # treatment in flight: the approval is recorded and the request waits,
  # still pending, for `Healer.Healing` to start it once the executor is
  # free (an `approval_queued` entry marks it). Past `max_queued/0` queued
  # requests for the patient: `{:error, :queue_full}`, nothing recorded.
  def record_queued(%Request{} = r, answer) do
    if length(queued(r.patient)) >= max_queued() do
      {:error, :queue_full}
    else
      log_and_insert(r, answer, "approval")

      {:ok, _} =
        IntentLog.append(r.treatment_id, "approval_queued", %{
          request: r.id,
          by: answer.approver.id,
          channel: answer.channel,
          reason: "busy"
        })

      Channel.notify(:updated, present(r))
      {:ok, %{state: "queued", remaining: 0}}
    end
  end

  @doc false
  # Pending requests whose approval was queued, oldest first: for `patient`,
  # or every patient (`:all`, at most 100). Each with the channel its last
  # approval came through.
  @spec queued(String.t() | :all) :: [{Request.t(), String.t() | nil}]
  def queued(patient) do
    from(r in Request,
      join: e in IntentEntry,
      on: e.treatment_id == r.treatment_id and e.event == "approval_queued",
      where: r.state == "pending" and fragment("?->>'request' = ?::text", e.data, r.id),
      order_by: [e.seq],
      limit: 100,
      select: {r, fragment("?->>'channel'", e.data)}
    )
    |> then(&if(patient == :all, do: &1, else: where(&1, [r], r.patient == ^patient)))
    |> Repo.all()
    |> Enum.uniq_by(fn {r, _} -> r.id end)
  end

  @doc false
  def queued?(%Request{id: id, state: "pending", patient: p}),
    do: Enum.any?(queued(p), fn {r, _} -> r.id == id end)

  def queued?(_r), do: false

  @doc false
  def record_denial(%Request{} = r, %Treatment{} = t, answer) do
    log_and_insert(r, answer, "approval_denied")
    reason = "denied by #{answer.approver.id}: #{reason(answer.reason)}"
    r = finish(r, "denied", reason)
    Healing.set_state!(t, "denied", reason)
    Channel.notify(:updated, present(r))
    {:ok, %{state: "denied", remaining: 0}}
  end

  defp log_and_insert(r, answer, event) do
    reason = answer.reason && reason(answer.reason)

    {:ok, _} =
      IntentLog.append(r.treatment_id, event, %{
        request: r.id,
        by: answer.approver.id,
        channel: answer.channel,
        relayed: answer.relayed,
        auth: auth(answer),
        steps_hash: r.steps_hash,
        reason: reason,
        grant_asked: answer[:grant]
      })

    Repo.insert!(%Decision{
      request_id: r.id,
      approver_id: answer.approver.id,
      decision: if(event == "approval_denied", do: "deny", else: "approve"),
      reason: reason,
      channel: LogText.cap(answer.channel, 64),
      relayed: answer.relayed,
      credential: credential(answer),
      at: DateTime.utc_now(),
      grant: if(event == "approval_denied", do: nil, else: answer[:grant])
    })
  end

  # The credential row the answer was given with: a personal token, or a
  # linked OIDC subject; "email" for OIDC by email, which has none (so an
  # API answer with nil was recorded by an older healer:
  # `Approvers.approval_holds?/4`).
  defp credential(%{auth: %{method: "token", credential: c}}) when is_binary(c), do: c

  defp credential(%{auth: %{method: "oidc", via: "subject", credential: c}}) when is_binary(c),
    do: c

  defp credential(%{auth: %{method: "oidc", via: "email"}}), do: "email"

  defp credential(_answer), do: nil

  # How the approver signed in (Healer.Approvals.Channel.answer/0), capped.
  defp auth(%{auth: %{} = auth}),
    do: Map.new(auth, fn {k, v} -> {k, if(is_binary(v), do: LogText.cap(v, 255), else: v)} end)

  defp auth(_answer), do: nil

  defp reason(text) when is_binary(text), do: LogText.cap(String.trim(text), @reason_bytes)
  defp reason(_), do: nil

  @doc false
  # Nobody answered in time: the treatment never runs.
  def expire(%Request{} = r, %Treatment{} = t) do
    {:ok, _} =
      IntentLog.append(t.id, "approval_expired", %{
        request: r.id,
        required: r.required,
        approvals: r.required - remaining(r)
      })

    r = finish(r, "expired", "nobody approved in time")
    if t.state in @waiting, do: Healing.set_state!(t, "expired", "approval expired")
    Channel.notify(:updated, present(r))
    r
  end

  @doc false
  # The plan changed: an approval is for the exact steps it showed.
  def void(%Request{} = r, %Treatment{} = t, why) do
    {:ok, _} = IntentLog.append(t.id, "approval_void", %{request: r.id, why: why})
    r = finish(r, "void", why)
    if t.state in @waiting, do: Healing.set_state!(t, "void", why)
    Channel.notify(:updated, present(r))
    r
  end

  defp finish(r, state, reason) do
    r
    |> Ecto.Changeset.change(
      state: state,
      reason: reason && LogText.cap(reason, @text_bytes),
      decided_at: DateTime.utc_now()
    )
    |> Repo.update!()
  end

  @doc false
  # Why the request no longer matches its treatment's plan, or nil.
  def changed(%Request{} = r, %Treatment{} = t, runbooks \\ nil) do
    cond do
      steps_hash(t) != r.steps_hash -> "the steps changed"
      (why = runbook_changed(t, runbooks)) != nil -> why
      true -> nil
    end
  end

  # Without a list (an answer, which may start the treatment): a database
  # runbook's state is read again from the database, not the runbook cache,
  # which can hold one retired from another process for up to `cache_ms`
  # (as Healer.Healing.commit/2 does before an automatic start). The sweep
  # passes the list it read once for all requests.
  defp runbook_changed(%Treatment{origin: "runbook"} = t, runbooks) do
    fresh? = runbooks == nil
    runbooks = runbooks || Runbooks.all()

    case Enum.find(runbooks, &(&1.name == t.runbook)) do
      nil ->
        "runbook #{t.runbook} is gone"

      rb ->
        cond do
          fresh? and retired?(rb) -> "runbook #{t.runbook} is gone"
          same_plan?(rb, t) -> nil
          true -> "runbook #{t.runbook} changed"
        end
    end
  end

  defp runbook_changed(_t, _runbooks), do: nil

  # A database runbook (a config runbook of that name wins it, as in
  # Runbooks.all/0) no longer in assist or auto.
  defp retired?(%{name: name}) do
    config? = Enum.any?(Application.get_env(:healer, :runbooks, []), &(&1.name == name))
    not config? and Library.state(name) == nil
  end

  # Without its incident a plan can't be filled in again: taken as unchanged
  # (the steps hash still holds the treatment to what was shown). Filled
  # for the namespace the treatment was proposed for, not the newest
  # signal's: a crash in another namespace of the patient is not a changed
  # runbook (older rows, with none stored: the newest signal's).
  defp same_plan?(rb, t) do
    case t.incident_id && Repo.get(Incident, t.incident_id) do
      %Incident{} = i ->
        {executor, steps} = Runbooks.plan_of(rb, i, t.namespace || :newest)
        # The evidence steps the healer put first (a security treatment,
        # Healer.Healing.Evidence) are not the runbook's.
        Runbooks.dump_executor(executor) == t.executor and
          normal(steps) == normal(Enum.reject(t.steps, & &1["added"]))

      _ ->
        true
    end
  end

  defp normal(steps) do
    Enum.map(steps, fn st ->
      remedy = st[:remedy] || st["remedy"]
      params = Map.get(st, :params, st["params"]) || %{}
      [to_string(remedy), canonical(Jason.decode!(Jason.encode!(params)))]
    end)
  end

  # --- Sweeping (from Healer.Healing) --------------------------------------

  @doc false
  # Pending requests to expire or void now, at most `limit` of each; and
  # waiting treatments without a request (from before approvals existed, or
  # whose request could not be made), which get one.
  def sweep(limit \\ 100) do
    now = DateTime.utc_now()

    due =
      Repo.all(
        from r in Request,
          where: r.state == "pending" and r.expires_at <= ^now,
          order_by: r.expires_at,
          limit: ^limit
      )

    for r <- due, t = Repo.get(Treatment, r.treatment_id), do: expire(r, t)

    runbooks = Runbooks.all()

    for r <-
          Repo.all(
            from r in Request, where: r.state == "pending", order_by: r.inserted_at, limit: ^limit
          ),
        t = Repo.get(Treatment, r.treatment_id),
        why = changed(r, t, runbooks),
        do: void(r, t, why)

    orphans()
    prune_nonces(now)
    :ok
  end

  defp orphans do
    from(t in Treatment,
      left_join: r in Request,
      on: r.treatment_id == t.id,
      where: t.state in @waiting and is_nil(r.id),
      limit: 50
    )
    |> Repo.all()
    |> Enum.each(&ensure/1)
  end

  @doc false
  # The request of a waiting treatment, opened now if it has none.
  def ensure(%Treatment{} = t) do
    case for_treatment(t.id) do
      %Request{} = r ->
        {:ok, r}

      nil ->
        incident = t.incident_id && Repo.get(Incident, t.incident_id)

        case open(t, incident) do
          {:error, :full} ->
            Healing.set_state!(t, "denied", "approval_queue_full")
            {:error, :full}

          other ->
            other
        end
    end
  end

  defp prune_nonces(now),
    do: Repo.delete_all(from n in Healer.Approvals.Nonce, where: n.expires_at < ^now)

  defp cfg(key, default),
    do: Keyword.get(Application.get_env(:healer, :approvals, []), key, default)
end
