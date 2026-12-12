defmodule Healer.Learning.Scribe do
  @moduledoc """
  The Scribe: when an incident closes, and no treatment of it is still in
  flight or waiting for people (`awaiting_approval`, `suggested`: it may
  still run), it writes the post-incident report (`Healer.Learning.Report`).
  The end of such a treatment (any end: kept, rolled back, denied, expired,
  void) writes it then. No model: the report is built from what the healer
  recorded.

    * the incident: patient, fingerprint, kind, source, subject, severity,
      first and last seen, closed;
    * signals: how many, by kind and by sender (the #{20} biggest senders);
    * the treatments: how many in all (`treatments_total`), whether some
      were left out (`treatments_truncated`), and the outcome over all of
      them; then at most #{20}, those that ran first, then the newest, each
      with who proposed it (runbook, operator), the
      policy decision and why, level, whether it was a security
      incident's, steps with their reversibility and outcome, the evidence
      captured before it acted (`Healer.Healing.Evidence`: at most #{4}
      captures, each with its SHA-384), approvals (who, when: from their own entries, however many
      others there are), the verification verdict, the outcome
      (`kept`, `rolled_back`, `frozen`, `denied`, `not_run`), the advice it
      carried, and its intent log entries (seq, event, hash; at most #{50},
      with `intent_total` and `intent_truncated`);
    * similar past incidents (`Healer.Learning.Similar`) and their outcomes.

  An incident that had no treatment at all is cheap for a sender to make (a
  signal of a new problem, then five quiet minutes), and reports are never
  deleted: its report is written only within a budget. First a share for
  the sender (`untreated_reports_per_hour_per_sender`, config `:learning`,
  default #{50}, in bursts of as many): the first of the incident's senders,
  oldest first (at most #{5} of them), whose share isn't used up pays, so
  one sender's flood, whatever the patients it may report for, uses up its
  own share before the patients' or the total, and can't hold back the
  report of an incident another sender reported too. Then each patient's own
  (`untreated_reports_per_hour`, default #{100}), so one patient's senders
  can't use up another's, and one for all patients together as a last
  resort (`untreated_reports_per_hour_total`, default #{1_000}); past any of
  them the incident has no report. A sender's share is kept under a digest
  of its name, so names of any length take the same room. A treated incident always gets one, and so does
  one an operator asks for (`write(id, budget: false)`, as
  `Healer.Learning.report/1` does).

  Stored once per incident; the database refuses changes, except `summary`,
  kept empty for a later agent-written summary, which may be set once.
  `render/1` turns a report into Markdown. Every string that came from a peer
  is capped in bytes (`Healer.LogText.cap/2`) and, in Markdown, set in a code
  span with backticks, pipes, backslashes and control characters replaced, so
  it can't add headings, links, table cells or lines; format characters
  (bidirectional overrides, zero-width ones) become `?`, so a name can't show
  as another.
  """

  import Ecto.Query

  alias Healer.Healing.{Evidence, IntentEntry, Treatment}
  alias Healer.Incidents.{Incident, SignalEvent}
  alias Healer.Ingest.Throttle
  alias Healer.Learning.{Report, Similar}
  alias Healer.LogText
  alias Healer.Repo

  # Running, or waiting for people (it may still run): the report waits.
  @active ~w(approved applying verifying rolling_back awaiting_approval suggested)
  @max_treatments 20
  @max_senders 20
  @max_entries 50
  @field 255
  @detail 1_024
  @max_evidence 4
  @max_log_lines 50

  @doc """
  Writes the report of a closed incident, if it has none yet. Returns the
  stored report (the one already there, if any).
  """
  @spec write(Ecto.UUID.t(), keyword()) ::
          {:ok, Report.t()}
          | {:error, :not_found | :incident_open | :in_flight | :untreated_over_budget}
  def write(incident_id, opts \\ []) do
    case Repo.get_by(Report, incident_id: incident_id) do
      %Report{} = r -> {:ok, r}
      nil -> write_new(incident_id, Keyword.get(opts, :budget, true))
    end
  end

  defp write_new(incident_id, budget?) do
    case Repo.get(Incident, incident_id) do
      nil ->
        {:error, :not_found}

      %Incident{status: "open"} ->
        {:error, :incident_open}

      incident ->
        cond do
          in_flight?(incident.id) ->
            {:error, :in_flight}

          budget? and not treated?(incident.id) and not untreated_budget?(incident) ->
            {:error, :untreated_over_budget}

          true ->
            insert(incident)
        end
    end
  end

  defp treated?(id), do: Repo.exists?(from t in Treatment, where: t.incident_id == ^id)

  defp untreated_budget?(incident) do
    learning = Application.get_env(:healer, :learning, [])
    per_sender = learning[:untreated_reports_per_hour_per_sender] || 50
    per_hour = learning[:untreated_reports_per_hour] || 100
    total = learning[:untreated_reports_per_hour_total] || 1_000

    Enum.any?(
      senders(incident.id),
      &(Throttle.take({:scribe_untreated_sender, &1}, 1, per_sender / 3600, per_sender) == 1)
    ) and
      Throttle.take({:scribe_untreated, incident.patient}, 1, per_hour / 3600, per_hour) == 1 and
      Throttle.take(:scribe_untreated, 1, total / 3600, total) == 1
  end

  @max_paying 5

  # The incident's first senders, oldest first, each as a digest of its
  # name (a bounded key); one shared key when none of its signals is left.
  defp senders(id) do
    from(s in SignalEvent,
      where: s.incident_id == ^id,
      group_by: s.sender,
      order_by: [asc: min(s.received_at), asc: s.sender],
      limit: @max_paying,
      select: s.sender
    )
    |> Repo.all()
    |> Enum.map(&:crypto.hash(:sha256, to_string(&1)))
    |> case do
      [] -> [:none]
      senders -> senders
    end
  end

  defp in_flight?(id),
    do: Repo.exists?(from t in Treatment, where: t.incident_id == ^id and t.state in @active)

  defp insert(incident) do
    report = build(incident)

    %Report{
      incident_id: incident.id,
      patient: incident.patient,
      fingerprint: incident.fingerprint,
      outcome: report["outcome"],
      report: report,
      written_at: DateTime.utc_now()
    }
    |> Repo.insert!(on_conflict: :nothing, conflict_target: [:incident_id])

    # If another writer got there first, theirs is the report.
    {:ok, Repo.get_by!(Report, incident_id: incident.id)}
  end

  @doc "The report's content, as stored (string keys)."
  @spec build(Incident.t()) :: map()
  def build(%Incident{} = i) do
    {treatments, total} = treatments(i.id)
    states = all_states(i.id)

    %{
      "version" => 1,
      "incident" => %{
        "id" => i.id,
        "patient" => cap(i.patient),
        "fingerprint" => i.fingerprint,
        "kind" => cap(i.kind),
        "source" => cap(i.source),
        "subject" => i.subject && cap(i.subject),
        "severity" => i.severity,
        "first_seen_at" => iso(i.first_seen_at),
        "last_seen_at" => iso(i.last_seen_at),
        "closed_at" => iso(i.closed_at)
      },
      "signals" => signals(i.id),
      "treatments" => treatments,
      "treatments_total" => total,
      "treatments_truncated" => total > length(treatments),
      "outcome" => outcome(Enum.map(states, &Similar.outcome/1)),
      "similar" => similar(i)
    }
  end

  defp signals(id) do
    by_kind =
      from(s in SignalEvent,
        where: s.incident_id == ^id,
        group_by: s.kind,
        order_by: [desc: count(s.id), asc: s.kind],
        select: {s.kind, count(s.id)}
      )
      |> Repo.all()

    by_sender =
      from(s in SignalEvent,
        where: s.incident_id == ^id,
        group_by: s.sender,
        order_by: [desc: count(s.id), asc: s.sender],
        limit: @max_senders,
        select: {s.sender, count(s.id)}
      )
      |> Repo.all()

    %{
      "total" => Enum.reduce(by_kind, 0, fn {_, n}, acc -> acc + n end),
      "by_kind" => Enum.map(by_kind, fn {k, n} -> %{"kind" => cap(k), "count" => n} end),
      "by_sender" =>
        Enum.map(by_sender, fn {s, n} -> %{"sender" => cap(s || ""), "count" => n} end)
    }
  end

  @ran ~w(approved applying verifying kept rolling_back rolled_back rollback_failed interrupted)

  # At most @max_treatments: those that ran first, then the newest; shown
  # in the order they were proposed. And how many there are in all.
  defp treatments(id) do
    total = Repo.aggregate(from(t in Treatment, where: t.incident_id == ^id), :count)

    kept =
      from(t in Treatment,
        where: t.incident_id == ^id,
        order_by: [
          desc: t.state in ^@ran,
          desc: t.inserted_at
        ],
        limit: @max_treatments
      )
      |> Repo.all()
      |> Enum.sort_by(& &1.inserted_at, DateTime)
      |> Enum.map(&treatment/1)

    {kept, total}
  end

  # Every treatment's state, in the order proposed: the outcome is over all.
  defp all_states(id),
    do:
      Repo.all(
        from t in Treatment,
          where: t.incident_id == ^id,
          order_by: [asc: t.inserted_at],
          select: t.state
      )

  defp treatment(%Treatment{} = t) do
    entries =
      from(e in IntentEntry,
        where: e.treatment_id == ^t.id,
        order_by: [asc: e.seq],
        limit: @max_entries
      )
      |> Repo.all()

    intent_total = intent_total(t, entries)
    decisive = decisive(t)

    %{
      "id" => t.id,
      "runbook" => cap(t.runbook),
      "origin" => t.origin || "runbook",
      "proposed_by" => t.proposed_by && cap(t.proposed_by),
      "decision" => t.decision,
      "reason" => t.reason && cap(t.reason),
      "level" => t.level,
      "state" => t.state,
      "outcome" => Similar.outcome(t.state),
      "executor" => cap(t.executor || "patient"),
      "senders" => Enum.map(t.senders || [], &cap/1),
      "steps" => Enum.map(t.steps, &step/1),
      "security" => t.security == true,
      "evidence" =>
        Enum.map(
          Evidence.for_treatment(t.id, @max_evidence),
          &%{"step" => &1.step, "sha384" => &1.sha384, "bytes" => &1.bytes, "data" => &1.data}
        ),
      "approvals" =>
        for(
          %{event: "approved"} = e <- decisive,
          do: %{"by" => cap(to_string(e.data["by"])), "at" => iso(e.at), "seq" => e.seq}
        ),
      "verdict" => verdict(decisive),
      "advice" => t.advice && cap(t.advice, @detail),
      "proposed_at" => iso(t.inserted_at),
      "intent_total" => intent_total,
      "intent_truncated" => intent_total > length(entries),
      "intent" =>
        Enum.map(entries, fn e ->
          %{
            "seq" => e.seq,
            "event" => cap(e.event),
            "at" => iso(e.at),
            "hash" => Base.encode16(e.hash, case: :lower)
          }
        end)
    }
  end

  defp intent_total(t, entries) do
    if length(entries) < @max_entries,
      do: length(entries),
      else: Repo.aggregate(from(e in IntentEntry, where: e.treatment_id == ^t.id), :count)
  end

  # Approvals and the verdict from their own entries, whatever else (refused
  # answers, say) fills the first #{@max_entries}.
  defp decisive(t) do
    from(e in IntentEntry,
      where:
        e.treatment_id == ^t.id and e.event in ["approved", "kept", "not_healthy", "contained"],
      order_by: [asc: e.seq],
      limit: @max_entries
    )
    |> Repo.all()
  end

  defp step(st),
    do: %{
      "remedy" => cap(to_string(st["remedy"])),
      "params" => bounded(st["params"] || %{}),
      "reversibility" => st["reversibility"],
      "outcome" => st["outcome"] && cap(st["outcome"], @detail),
      "detail" => st["detail"] && cap(st["detail"], @detail)
    }

  # The verification verdict: the last kept, not_healthy or contained entry.
  defp verdict(entries) do
    entries
    |> Enum.filter(&(&1.event in ["kept", "not_healthy", "contained"]))
    |> List.last()
    |> case do
      nil -> nil
      e -> cap(to_string(e.data["verdict"]))
    end
  end

  # frozen wins; then the latest treatment that ran; then the latest that didn't.
  defp outcome([]), do: "untreated"

  defp outcome(outcomes) do
    cond do
      "frozen" in outcomes -> "frozen"
      ran = Enum.find(Enum.reverse(outcomes), &(&1 in ["kept", "rolled_back"])) -> ran
      true -> List.last(outcomes)
    end
  end

  defp similar(i) do
    i
    |> Similar.find(3)
    |> Enum.map(fn s ->
      %{
        "incident_id" => s.incident_id,
        "match" => Atom.to_string(s.match),
        "score" => s.score,
        "outcome" => s.outcome,
        "first_seen_at" => iso(s.first_seen_at)
      }
    end)
  rescue
    _ -> []
  end

  # A step's params, bounded: strings capped, at most 20 entries per level, 4 deep.
  defp bounded(v, depth \\ 0)
  defp bounded(_v, depth) when depth > 4, do: nil

  defp bounded(%{} = m, depth),
    do: m |> Enum.take(20) |> Map.new(fn {k, v} -> {cap(to_string(k)), bounded(v, depth + 1)} end)

  defp bounded(l, depth) when is_list(l),
    do: l |> Enum.take(20) |> Enum.map(&bounded(&1, depth + 1))

  defp bounded(s, _depth) when is_binary(s), do: cap(s)
  defp bounded(v, _depth), do: v

  defp cap(s, n \\ @field), do: LogText.cap(s, n)

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  @doc "A stored report as Markdown."
  @spec render(Report.t()) :: String.t()
  def render(%Report{report: r} = report) do
    i = r["incident"]

    [
      "# Incident report: #{code(i["patient"])} #{code(i["kind"])}",
      "",
      "- Incident: #{code(i["id"])}",
      "- Patient: #{code(i["patient"])}",
      "- Fingerprint: #{code(i["fingerprint"])}",
      "- Kind: #{code(i["kind"])}, source: #{code(i["source"])}, subject: #{code(i["subject"] || "-")}",
      "- Severity: #{i["severity"]}",
      "- First seen: #{i["first_seen_at"]}; last seen: #{i["last_seen_at"]}; closed: #{i["closed_at"]}",
      "- Outcome: **#{r["outcome"]}**",
      "- Written: #{DateTime.to_iso8601(report.written_at)}",
      "",
      "## Timeline",
      "",
      timeline(r),
      "",
      "## Signals",
      "",
      "Signals in all: #{r["signals"]["total"]}.",
      "",
      "| Kind | Count |",
      "|------|-------|",
      Enum.map(r["signals"]["by_kind"], &"| #{code(&1["kind"])} | #{&1["count"]} |"),
      "",
      "| Sender | Count |",
      "|--------|-------|",
      Enum.map(r["signals"]["by_sender"], &"| #{code(&1["sender"])} | #{&1["count"]} |"),
      "",
      "## Treatments",
      "",
      treatments_md(r["treatments"]),
      "## Similar incidents",
      "",
      similar_md(r["similar"]),
      "",
      "## Summary",
      "",
      report.summary || "_None yet: kept for an agent-written summary._"
    ]
    |> List.flatten()
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp timeline(r) do
    i = r["incident"]

    events =
      [{i["first_seen_at"], "first signal"}] ++
        Enum.flat_map(r["treatments"], fn t ->
          Enum.map(
            t["intent"],
            &{&1["at"], "#{&1["event"]} (treatment #{short(t["id"])}, seq #{&1["seq"]})"}
          )
        end) ++
        [{i["last_seen_at"], "last signal"}, {i["closed_at"], "closed"}]

    events
    |> Enum.reject(fn {at, _} -> is_nil(at) end)
    |> Enum.sort_by(fn {at, _} -> at end)
    |> Enum.map(fn {at, what} -> "- #{at} #{code(what)}" end)
  end

  defp treatments_md([]), do: ["None.", ""]

  defp treatments_md(ts) do
    ts
    |> Enum.with_index(1)
    |> Enum.map(fn {t, n} ->
      [
        "### #{n}. #{code(t["runbook"])}: #{t["outcome"]}",
        "",
        "- Treatment: #{code(t["id"])}, proposed #{t["proposed_at"]} by #{proposer(t)}",
        "- Decision: #{t["decision"]} (#{code(t["reason"] || "")}), level #{t["level"]}, state #{t["state"]}",
        "- Executor: #{code(t["executor"])}; senders: #{Enum.map_join(t["senders"], ", ", &code/1)}",
        security_md(t["security"]),
        "- Approvals: #{approvals(t["approvals"])}",
        "- Verification: #{t["verdict"] || "none"}",
        if(t["advice"], do: "- Advice: #{code(t["advice"])}", else: []),
        "",
        "| Step | Remedy | Params | Reversibility | Outcome |",
        "|------|--------|--------|---------------|---------|",
        t["steps"]
        |> Enum.with_index()
        |> Enum.map(fn {st, k} ->
          "| #{k} | #{code(st["remedy"])} | #{code(Jason.encode!(st["params"]))} | #{st["reversibility"] || "-"} | #{code(st["outcome"] || "-")}#{if st["detail"], do: " " <> code(st["detail"])} |"
        end),
        "",
        evidence_md(t["evidence"] || []),
        "Intent log: " <>
          Enum.map_join(
            t["intent"],
            ", ",
            &"#{&1["seq"]} #{&1["event"]} `#{String.slice(&1["hash"], 0, 16)}`"
          ),
        if(t["intent_truncated"],
          do:
            "(the first #{length(t["intent"])} of #{t["intent_total"]} entries; the intent log has them all)",
          else: []
        ),
        ""
      ]
    end)
  end

  defp security_md(true), do: "- Security incident: every treatment waits for people"
  defp security_md(_), do: []

  # Evidence is data from a probe, and through it from the patient's own
  # containers: every string of it in a code span (code/1), log lines each
  # on its own, whatever their shape. Anything that isn't the shape a
  # capture has is left out.
  defp evidence_md([]), do: []

  defp evidence_md(list) do
    [
      "Evidence captured before it acted:",
      "",
      Enum.map(list, fn e ->
        d = map(e["data"])

        [
          "- Step #{e["step"]}: #{code(text(d["workload"]))} in #{code(text(d["namespace"]))}, " <>
            "captured #{code(text(d["captured_at"]))}, #{e["bytes"]} bytes, SHA-384 #{code(e["sha384"])}",
          Enum.map(list(d["pods"]), &pod_md(map(&1))),
          omitted(d["pods_omitted"], "pods")
        ]
      end),
      ""
    ]
  end

  defp pod_md(p) do
    [
      "  - Pod #{code(text(p["name"]))} on #{code(text(p["node"]))}, #{code(text(p["phase"]))}, " <>
        "service account #{code(text(p["service_account"]))}",
      "    - Labels: #{code(text(p["labels"]))}",
      "    - Spec: #{code(text(p["spec"]))}",
      Enum.map(list(p["images"]), fn i ->
        i = map(i)

        "    - Image of #{code(text(i["container"]))}: #{code(text(i["image"]))}, digest #{code(text(i["image_id"]))}"
      end),
      Enum.map(list(p["network_policies"]), fn np ->
        np = map(np)
        "    - NetworkPolicy #{code(text(np["name"]))}: #{code(text(np["spec"]))}"
      end),
      Enum.map(list(p["logs"]), &log_md(map(&1)))
    ]
  end

  defp log_md(%{"error" => error} = l) when is_binary(error),
    do: "    - Log of #{code(text(l["container"]))}: not read (#{code(error)})"

  defp log_md(l) do
    lines = l["lines"] |> text() |> String.split("\n", trim: true) |> Enum.take(-@max_log_lines)

    [
      "    - Log of #{code(text(l["container"]))}, last #{length(lines)} lines:",
      Enum.map(lines, &"      - #{code(&1)}")
    ]
  end

  defp omitted(n, what) when is_number(n) and n > 0, do: "  - #{trunc(n)} #{what} left out"
  defp omitted(_n, _what), do: []

  defp map(%{} = m), do: m
  defp map(_v), do: %{}
  defp list(l) when is_list(l), do: l
  defp list(_v), do: []
  defp text(v) when is_binary(v), do: v
  defp text(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp text(_v), do: ""

  defp proposer(%{"origin" => "operator", "proposed_by" => by}), do: "operator #{code(by || "")}"
  defp proposer(%{"runbook" => rb}), do: "runbook #{code(rb)}"

  defp approvals([]), do: "none"

  defp approvals(list),
    do: Enum.map_join(list, ", ", &"#{code(&1["by"])} at #{&1["at"]} (seq #{&1["seq"]})")

  defp similar_md([]), do: "None found."

  defp similar_md(list),
    do:
      Enum.map(list, fn s ->
        "- #{code(s["incident_id"])}: #{s["match"]}, score #{s["score"]}, #{s["outcome"]} (first seen #{s["first_seen_at"]})"
      end)

  defp short(id), do: String.slice(id, 0, 8)

  @doc false
  # A value set as Markdown code: no backticks, no control characters, so it
  # stays one span on one line whatever a peer put in it. Pipes and
  # backslashes become look-alikes that need no escape (`¦`, `⧵`), so no
  # renderer's escape rules can end a table cell or the span early.
  @spec code(term()) :: String.t()
  def code(v) do
    text =
      v
      |> to_string()
      |> LogText.cap(@detail)
      |> String.replace(~r/[\p{Cc}\p{Zl}\p{Zp}]/u, " ")
      |> String.replace(~r/\p{Cf}/u, "?")
      |> String.replace("`", "'")
      |> String.replace("\\", "⧵")
      |> String.replace("|", "¦")

    "`" <> text <> "`"
  end
end
