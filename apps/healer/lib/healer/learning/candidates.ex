defmodule Healer.Learning.Candidates do
  @moduledoc """
  Runbook candidates: what a kept treatment that a human approved could
  teach, and the human decision on it.

  A treatment becomes (or adds evidence to) a candidate only when all of
  these hold:

    * it was **kept** after verification (never rolled back, frozen, denied or
      never run);
    * people **approved** it (an `approved` entry in the intent log naming
      its approvers, as `Healer.Approvals` writes it);
    * no runbook proposed it (`origin` is not `runbook`): a runbook's own
      runs go to its record (`Healer.Learning.Track`), and promoting them
      would only copy it;
    * every principal that sent its incident's signals is one of the
      treatment's `senders` (as `Healer.Healing.Runbooks.allows?/3` reads
      them): a signal from anyone else and nothing is learned;
    * the incident is not an overflow incident, and every step was applied.

  The candidate's trigger is the incident's exact patient, kind, source and
  subject; its steps, params, `executor` and `senders` are the treatment's,
  exactly as stored, never widened. There is one candidate per trigger, steps
  and scope; another kept treatment adds its incident to the evidence (the
  newest #{20}) and counts. A patient has at most `max_pending_per_patient`
  pending candidates (config `:learning`, default 20).

  Only a human turns a candidate into a runbook (`promote/2`) or sets it
  aside (`reject/2`); both are written to the intent log first. A promoted
  runbook is `learned`, in `assist`: every run waits for approval.
  """

  require Logger

  import Ecto.Query

  alias Healer.Healing.{IntentEntry, IntentLog, Runbooks, Treatment}
  alias Healer.Incidents.{Incident, SignalEvent}
  alias Healer.Learning.{Candidate, Library, Runbook}
  alias Healer.LogText
  alias Healer.Repo

  @evidence 20
  @max_senders 100
  @who_bytes 64
  # The name heals itself signs automatic changes with; never a human's.
  @system "heals"

  @doc """
  Records what a finished treatment teaches. `{:ok, candidate}`, or
  `{:skip, why}`.
  """
  @spec record(Treatment.t()) :: {:ok, Candidate.t()} | {:skip, atom()}
  def record(%Treatment{} = t) do
    with :ok <- kept(t),
         :ok <- not_from_runbook(t),
         :ok <- approved(t),
         {:ok, incident} <- incident(t),
         :ok <- not_overflow(incident),
         :ok <- applied(t),
         :ok <- senders(t, incident) do
      upsert(t, incident)
    end
  end

  defp kept(%Treatment{state: "kept"}), do: :ok
  defp kept(_t), do: {:skip, :not_kept}

  defp not_from_runbook(%Treatment{origin: "runbook"}), do: {:skip, :runbook}
  defp not_from_runbook(_t), do: :ok

  # Approved by people: the `approved` entry `Healer.Approvals` writes names
  # the approvers (never heals itself).
  defp approved(t) do
    from(e in IntentEntry,
      where: e.treatment_id == ^t.id and e.event == "approved",
      select: e.data
    )
    |> Repo.all()
    |> Enum.any?(fn data ->
      case data["approvers"] do
        [_ | _] = ids -> Enum.all?(ids, &(is_binary(&1) and &1 not in ["", @system]))
        _ -> false
      end
    end)
    |> if(do: :ok, else: {:skip, :not_approved})
  end

  defp incident(%Treatment{incident_id: nil}), do: {:skip, :no_incident}

  defp incident(t) do
    case Repo.get(Incident, t.incident_id) do
      nil -> {:skip, :no_incident}
      i -> {:ok, i}
    end
  end

  defp not_overflow(i) do
    if i.patient == "heals.overflow" or i.source == "heals.overflow" or
         String.starts_with?(i.fingerprint, "heals-overflow"),
       do: {:skip, :overflow},
       else: :ok
  end

  defp applied(t) do
    if t.steps != [] and Enum.all?(t.steps, &(&1["outcome"] == "applied")),
      do: :ok,
      else: {:skip, :not_applied}
  end

  # Every sender of the incident's signals must be one of the treatment's.
  defp senders(t, i) do
    allowed = Enum.map(t.senders || [t.executor || "patient"], &Runbooks.load_executor/1)

    sent =
      from(e in SignalEvent,
        where: e.incident_id == ^i.id,
        distinct: true,
        select: e.sender,
        limit: ^(@max_senders + 1)
      )
      |> Repo.all()

    cond do
      sent == [] -> {:skip, :no_signals}
      length(sent) > @max_senders -> {:skip, :too_many_senders}
      Enum.all?(sent, fn s -> Enum.any?(allowed, &Runbooks.allows?(&1, s, i.patient)) end) -> :ok
      true -> {:skip, :untrusted_sender}
    end
  end

  defp upsert(t, i) do
    # The evidence steps the healer adds to a security treatment
    # (Healer.Healing.Evidence) are the healer's, not the treatment's plan.
    steps =
      t.steps
      |> Enum.reject(& &1["added"])
      |> Enum.map(&%{"remedy" => &1["remedy"], "params" => &1["params"] || %{}})

    executor = t.executor || "patient"
    senders = t.senders || [executor]
    hash = steps_hash(steps, executor, senders)

    case find(i, hash) do
      # Its runbook exists: the runbook's record takes it from here.
      %Candidate{state: "promoted"} ->
        {:skip, :covered}

      %Candidate{} = c ->
        c
        |> Ecto.Changeset.change(
          kept_count: c.kept_count + 1,
          evidence: Enum.take(Enum.uniq([i.id | c.evidence]), @evidence)
        )
        |> Repo.update()

      nil ->
        new(t, i, steps, executor, senders, hash)
    end
  end

  defp new(t, i, steps, executor, senders, hash) do
    cond do
      Repo.exists?(from r in Runbook, where: r.name == ^name(i, hash)) ->
        {:skip, :covered}

      pending(i.patient) >= max_pending() ->
        Logger.warning(
          "learning: #{LogText.quoted(i.patient)} has #{max_pending()} pending candidates; not recording another"
        )

        {:skip, :too_many_candidates}

      true ->
        insert(t, i, steps, executor, senders, hash)
    end
  end

  defp insert(t, i, steps, executor, senders, hash) do
    c =
      Repo.insert!(%Candidate{
        patient: i.patient,
        kind: i.kind,
        source: i.source,
        subject: i.subject,
        steps: steps,
        steps_hash: hash,
        executor: executor,
        senders: senders,
        level: t.level || 0,
        reversible: Enum.all?(t.steps, &(&1["reversibility"] == "reversible")),
        kept_count: 1,
        evidence: [i.id]
      })

    {:ok, _} =
      IntentLog.append(t.id, "candidate_recorded", %{
        candidate: c.id,
        incident: i.id,
        steps: steps,
        executor: executor,
        senders: senders
      })

    Logger.info(
      "learning: runbook candidate #{c.id} for #{LogText.quoted(i.patient)} #{LogText.quoted(i.kind)} #{LogText.quoted(i.source)}"
    )

    {:ok, c}
  end

  defp find(i, hash) do
    Repo.one(
      from c in Candidate,
        where:
          c.patient == ^i.patient and c.kind == ^i.kind and c.source == ^i.source and
            fragment("COALESCE(?, '')", c.subject) == ^(i.subject || "") and
            c.steps_hash == ^hash
    )
  end

  defp pending(patient),
    do:
      Repo.aggregate(
        from(c in Candidate, where: c.patient == ^patient and c.state == "pending"),
        :count
      )

  defp max_pending,
    do: Application.get_env(:healer, :learning, [])[:max_pending_per_patient] || 20

  @doc false
  # Steps and scope, canonical: the same treatment always hashes the same.
  def steps_hash(steps, executor, senders) do
    [Enum.map(steps, &[&1["remedy"], canonical(&1["params"])]), executor, senders]
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp canonical(%{} = m), do: m |> Enum.sort() |> Enum.map(fn {k, v} -> [k, canonical(v)] end)
  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v

  @doc """
  The name a candidate's runbook gets: `learned/<patient>/<kind>/<hash>`,
  the hash over its trigger, steps and scope; patient and kind keep only
  letters, digits, `.`, `_` and `-` (anything else becomes `_`).
  """
  @spec name(Candidate.t() | Incident.t(), String.t()) :: String.t()
  def name(trigger, steps_hash) do
    id =
      [trigger.patient, trigger.kind, trigger.source, trigger.subject || "", steps_hash]
      |> Enum.join(<<0x1F>>)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    "learned/#{slug(trigger.patient, 96)}/#{slug(trigger.kind, 64)}/#{id}"
  end

  # Only letters, digits, `.`, `_` and `-` from a peer's string go into a
  # name, which operators read in terminals and logs.
  defp slug(s, max),
    do: s |> LogText.cap(max) |> String.replace(~r/[^A-Za-z0-9._-]/u, "_")

  @doc "A human promotes a pending candidate to a learned runbook in `assist`."
  @spec promote(Ecto.UUID.t(), keyword()) ::
          {:ok, Runbook.t()}
          | {:error,
             :invalid_by
             | :not_found
             | {:not_pending, String.t()}
             | :name_taken
             | :contract_namespace}
  def promote(id, opts) do
    with {:ok, by} <- human(opts[:by]),
         {:ok, c} <- pending_candidate(id),
         name = name(c, c.steps_hash),
         :ok <- free(name),
         :ok <- contract_without_namespace(c, name) do
      {:ok, _} =
        IntentLog.append(nil, "runbook_promoted", %{
          candidate: c.id,
          runbook: name,
          by: by,
          trigger: %{patient: c.patient, kind: c.kind, source: c.source, subject: c.subject},
          steps: c.steps,
          executor: c.executor,
          senders: c.senders,
          state: "assist"
        })

      now = DateTime.utc_now()

      promoted = Repo.transaction(fn -> insert_promoted(c, name, by, now) end)

      case promoted do
        {:ok, rb} ->
          Library.invalidate()
          Logger.info("learning: #{LogText.quoted(by)} promoted #{LogText.quoted(name)} (assist)")
          {:ok, rb}

        {:error, :not_pending} ->
          conflict(c.id, "promote")
      end
    end
  end

  # In one transaction: the candidate, still pending (a concurrent reject or
  # promote wins otherwise), becomes promoted, and its runbook is inserted.
  defp insert_promoted(c, name, by, now) do
    {n, _} =
      Repo.update_all(
        from(x in Candidate, where: x.id == ^c.id and x.state == "pending"),
        set: [state: "promoted", decided_by: by, decided_at: now, runbook: name]
      )

    if n != 1, do: Repo.rollback(:not_pending)

    Repo.insert!(%Runbook{
      name: name,
      patient: c.patient,
      kind: c.kind,
      source: c.source,
      subject: c.subject,
      reason:
        LogText.cap("Learned from #{c.kept_count} kept treatment(s); promoted by #{by}.", 255),
      steps: c.steps,
      executor: c.executor,
      senders: c.senders,
      origin: "learned",
      state: "assist",
      candidate_id: c.id,
      promoted_by: by,
      state_changed_at: now
    })
  end

  # A contract rule has no namespace (Runbooks.check/1): a candidate learned
  # from a contract breach whose steps name one is not promoted.
  defp contract_without_namespace(c, name) do
    rb = %Runbook{
      name: name,
      patient: c.patient,
      kind: c.kind,
      source: c.source,
      subject: c.subject,
      steps: c.steps,
      executor: c.executor,
      senders: c.senders,
      origin: "learned",
      state: "assist"
    }

    case Runbooks.check([Library.to_runbook(rb)]) do
      :ok -> :ok
      {:error, _why} -> {:error, :contract_namespace}
    end
  end

  @doc false
  # Started after Healer.Repo: as Runbooks.check/1 does for the config
  # runbooks, the healer refuses to start while a database runbook that can
  # match (assist or auto) treats a contract rule and names a namespace,
  # stored before the database refused them. Retire it with `mix
  # healer.learning retire <name>`. A database that can't be read stops
  # nothing: no database runbook matches until it can be.
  @spec check_stored() :: :ignore | {:error, {:stored_runbook, String.t()}}
  def check_stored do
    stored =
      Repo.all(
        from r in Runbook,
          where: r.state in ["assist", "auto"] and r.kind == "vital",
          where: like(r.source, "contract/%")
      )

    case Runbooks.check(Enum.map(stored, &Library.to_runbook/1)) do
      :ok ->
        :ignore

      {:error, why} ->
        why = "database #{why}; retire it: mix healer.learning retire <name>"
        Logger.error("learning: #{why}")
        {:error, {:stored_runbook, why}}
    end
  rescue
    e ->
      Logger.warning(
        "learning: database runbooks not checked: #{LogText.quoted(Exception.message(e))}"
      )

      :ignore
  end

  # The candidate was decided by someone else between the read and the write.
  defp conflict(id, action) do
    state = Repo.one(from x in Candidate, where: x.id == ^id, select: x.state)

    {:ok, _} =
      IntentLog.append(nil, "candidate_conflict", %{candidate: id, action: action, found: state})

    {:error, {:not_pending, state}}
  end

  @doc "A human sets a pending candidate aside; it is never proposed again."
  @spec reject(Ecto.UUID.t(), keyword()) ::
          {:ok, Candidate.t()} | {:error, :invalid_by | :not_found | {:not_pending, String.t()}}
  def reject(id, opts) do
    with {:ok, by} <- human(opts[:by]),
         {:ok, c} <- pending_candidate(id) do
      reason = opts[:reason] && LogText.cap(to_string(opts[:reason]), 255)

      {:ok, _} =
        IntentLog.append(nil, "candidate_rejected", %{candidate: c.id, by: by, reason: reason})

      {n, _} =
        Repo.update_all(
          from(x in Candidate, where: x.id == ^c.id and x.state == "pending"),
          set: [state: "rejected", decided_by: by, decided_at: DateTime.utc_now()]
        )

      if n == 1, do: {:ok, Repo.get!(Candidate, c.id)}, else: conflict(c.id, "reject")
    end
  end

  @doc "A human retires a database runbook: it never matches again."
  @spec retire(String.t(), keyword()) ::
          {:ok, Runbook.t()}
          | {:error, :invalid_by | :not_found | :retired | {:changed, String.t()}}
  def retire(name, opts) do
    with {:ok, by} <- human(opts[:by]) do
      case Repo.get_by(Runbook, name: to_string(name)) do
        nil ->
          {:error, :not_found}

        %Runbook{state: "retired"} ->
          {:error, :retired}

        rb ->
          retire_runbook(rb, by)
      end
    end
  end

  defp retire_runbook(rb, by) do
    {:ok, _} =
      IntentLog.append(nil, "runbook_retired", %{runbook: rb.name, by: by, was: rb.state})

    with {:ok, rb} <- set_state(rb, "retired") do
      Logger.info("learning: #{LogText.quoted(by)} retired #{LogText.quoted(rb.name)}")
      {:ok, rb}
    end
  end

  @doc false
  # Moves a runbook from the state it was read in to `state`, only if it is
  # still in it: another writer (the learning server, `mix healer.learning`
  # beside it) may have changed it since. A change that lost the race is
  # written to the intent log too (`runbook_state_conflict`), after the entry
  # that announced it.
  @spec set_state(Runbook.t(), String.t()) ::
          {:ok, Runbook.t()} | {:error, {:changed, String.t()}}
  def set_state(%Runbook{} = rb, state) do
    now = DateTime.utc_now()

    {n, _} =
      Repo.update_all(
        from(r in Runbook, where: r.id == ^rb.id and r.state == ^rb.state),
        set: [state: state, state_changed_at: now]
      )

    Library.invalidate()

    if n == 1 do
      {:ok, %{rb | state: state, state_changed_at: now}}
    else
      current = Repo.one(from r in Runbook, where: r.id == ^rb.id, select: r.state)

      {:ok, _} =
        IntentLog.append(nil, "runbook_state_conflict", %{
          runbook: rb.name,
          expected: rb.state,
          to: state,
          found: current
        })

      {:error, {:changed, current}}
    end
  end

  # A person's name: a non-empty string, never heals itself.
  defp human(by) when is_binary(by) and by != "" do
    case LogText.cap(by, @who_bytes) do
      @system -> {:error, :invalid_by}
      who -> {:ok, who}
    end
  end

  defp human(_by), do: {:error, :invalid_by}

  defp pending_candidate(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Candidate{} = c <- Repo.get(Candidate, id) do
      if c.state == "pending", do: {:ok, c}, else: {:error, {:not_pending, c.state}}
    else
      _ -> {:error, :not_found}
    end
  end

  # A config runbook's name is never taken by a learned one; nor is a
  # database runbook's.
  defp free(name) do
    config = Application.get_env(:healer, :runbooks, [])

    if Enum.any?(config, &(&1.name == name)) or
         Repo.exists?(from r in Runbook, where: r.name == ^name),
       do: {:error, :name_taken},
       else: :ok
  end
end
