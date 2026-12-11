defmodule Healer.LearningFixtures do
  @moduledoc false
  # Incidents, signals and treatments written straight to the database, for
  # learning tests that don't need a probe.

  alias Healer.Healing.{IntentLog, Treatment}
  alias Healer.Incidents.{Incident, SignalEvent}
  alias Healer.Repo

  def incident(patient, attrs \\ %{}) do
    now = DateTime.utc_now()
    kind = attrs[:kind] || "crash"
    source = attrs[:source] || "cache/prices"
    subject = Map.get(attrs, :subject, "stale entries")

    Repo.insert!(%Incident{
      patient: patient,
      fingerprint: attrs[:fingerprint] || fingerprint([patient, kind, source, subject || ""]),
      kind: kind,
      source: source,
      subject: subject,
      severity: "error",
      status: attrs[:status] || "closed",
      signal_count: 1,
      first_seen_at: attrs[:first_seen_at] || now,
      last_seen_at: now,
      closed_at: if((attrs[:status] || "closed") == "closed", do: now)
    })
  end

  # As HealCore.Signal.fingerprint/1 computes it.
  defp fingerprint(parts),
    do:
      parts
      |> Enum.join(<<0x1F>>)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

  def signal_from(%Incident{} = i, sender, n \\ 1) do
    for k <- 1..n do
      Repo.insert!(%SignalEvent{
        incident_id: i.id,
        signal_id: "sig-#{System.unique_integer([:positive])}-#{k}",
        sender: sender,
        patient: i.patient,
        kind: i.kind,
        source: i.source,
        subject: i.subject,
        severity: "error",
        data: %{},
        occurred_at: DateTime.utc_now(),
        received_at: DateTime.utc_now()
      })
    end
  end

  @treatment %{
    runbook: "(operator)",
    origin: "operator",
    proposed_by: "alice",
    executor: "patient",
    senders: ["patient"],
    level: 2,
    reversibility: "reversible",
    state: "kept",
    decision: "approve",
    approved: true,
    approved_by: "alice",
    inserted_at: nil
  }

  def treatment(%Incident{} = i, attrs \\ %{}) do
    a = Map.merge(@treatment, attrs)

    steps =
      a[:steps] ||
        [
          %{
            "remedy" => "bump",
            "params" => %{"by" => 1},
            "reversibility" => a.reversibility,
            "outcome" => "applied"
          }
        ]

    t =
      Repo.insert!(%Treatment{
        patient: i.patient,
        incident_id: i.id,
        fingerprint: i.fingerprint,
        runbook: a.runbook,
        origin: a.origin,
        proposed_by: a.proposed_by,
        executor: a.executor,
        senders: a.senders,
        level: a.level,
        steps: steps,
        state: a.state,
        decision: a.decision,
        reason: "test",
        inserted_at: a.inserted_at
      })

    if a.approved,
      do:
        {:ok, _} =
          IntentLog.append(t.id, "approved", %{by: a.approved_by, approvers: [a.approved_by]})

    t
  end
end
