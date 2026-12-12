defmodule Healer.Learning do
  @moduledoc """
  Learning down the ladder (Phase 4, `docs/19-learning.md`): what the healer
  keeps from each incident, so the next one is cheaper. Deterministic: no
  model. Phase 3's agents will write the `summary` of a report and propose
  treatments through `Healer.Healing.propose/3`; nothing here needs them.

    * **Scribe** (`Healer.Learning.Scribe`): a post-incident report, written
      when an incident closes, immutable. `report/1` renders it as Markdown.
    * **Candidates** (`Healer.Learning.Candidates`): a kept treatment that a
      human approved, and that no runbook proposed, becomes a runbook
      candidate. Only a human promotes it (`promote/2`) or rejects it
      (`reject/2`). A promoted runbook is `learned` and starts in `assist`.
    * **Track** (`Healer.Learning.Track`): every runbook's record; a learned
      runbook graduates to `auto` only if the config allows it, and drops back
      to `assist` after rollbacks.
    * **Similar** (`Healer.Learning.Similar`): past incidents like this one,
      and how they ended. Advisory: the policy gate never reads it.

  The operator surface is these functions (IEx, or a release's remote shell)
  and `mix healer.learning` (`Healer.Learning.CLI`).
  """

  alias Healer.Incidents.Incident
  alias Healer.Learning.{Candidate, Candidates, Report, Scribe, Similar, Track}
  alias Healer.Repo

  import Ecto.Query

  @doc """
  The Markdown report of a closed incident, written now if it has none yet
  (an operator's request: outside the budget of untreated incidents' reports).
  """
  @spec report(Ecto.UUID.t()) ::
          {:ok, String.t()} | {:error, :not_found | :incident_open | :in_flight}
  def report(incident_id) do
    with {:ok, id} <- uuid(incident_id),
         {:ok, %Report{} = r} <- Scribe.write(id, budget: false) do
      {:ok, Scribe.render(r)}
    end
  end

  @doc """
  Sets a report's summary, once (the seam for an agent-written summary).
  Capped at #{4_096} bytes.
  """
  @spec summarize(Ecto.UUID.t(), String.t()) :: {:ok, Report.t()} | {:error, term()}
  def summarize(incident_id, text) when is_binary(text) do
    with {:ok, id} <- uuid(incident_id),
         %Report{summary: nil} = r <- Repo.get_by(Report, incident_id: id) do
      r
      |> Ecto.Changeset.change(summary: Healer.LogText.cap(text, 4_096))
      |> Repo.update()
    else
      %Report{} -> {:error, :already_summarized}
      nil -> {:error, :not_found}
      error -> error
    end
  end

  @doc "Runbook candidates in a state (default `pending`), newest first, at most 100."
  @spec candidates(String.t()) :: [Candidate.t()]
  def candidates(state \\ "pending") do
    Repo.all(
      from c in Candidate,
        where: c.state == ^state,
        order_by: [desc: c.updated_at],
        limit: 100
    )
  end

  defdelegate promote(candidate_id, opts), to: Candidates
  defdelegate reject(candidate_id, opts), to: Candidates
  defdelegate retire(runbook_name, opts), to: Candidates

  @doc "Every runbook, config and database, with its record."
  @spec runbooks() :: [map()]
  defdelegate runbooks(), to: Track

  @doc """
  Past incidents like an incident (given as itself or its id) or a text,
  best first (`Healer.Learning.Similar`).
  """
  @spec similar(Incident.t() | Ecto.UUID.t() | String.t(), pos_integer()) ::
          [Similar.result()] | {:error, :not_found}
  def similar(incident_or_text, limit \\ 5)
  def similar(%Incident{} = i, limit), do: Similar.find(i, limit)

  def similar(text, limit) when is_binary(text) do
    with {:ok, id} <- uuid(text),
         %Incident{} = i <- Repo.get(Incident, id) do
      Similar.find(i, limit)
    else
      _ -> Similar.find(text, limit)
    end
  end

  @doc """
  The future agent tool `similar_incidents(text)`: past incidents like a
  free text, as plain JSON-ready maps. Read-only and bounded like
  `similar/2`.
  """
  @spec similar_incidents(String.t(), pos_integer()) :: [map()]
  def similar_incidents(text, limit \\ 5) when is_binary(text) do
    text
    |> Similar.find(limit)
    |> Enum.map(fn s ->
      %{
        "incident_id" => s.incident_id,
        "patient" => s.patient,
        "kind" => s.kind,
        "source" => s.source,
        "subject" => s.subject,
        "match" => Atom.to_string(s.match),
        "score" => s.score,
        "outcome" => s.outcome,
        "first_seen_at" => DateTime.to_iso8601(s.first_seen_at)
      }
    end)
  end

  @doc """
  Advice for a proposal, from the most recent similar incident of the same
  patient (same fingerprint or same kind and source) that was treated: a
  sentence, or nil. Advisory only: it never makes the gate allow more.
  """
  @spec advice(Incident.t()) :: String.t() | nil
  def advice(%Incident{} = i) do
    i
    |> Similar.find(3)
    |> Enum.find(&(&1.match in [:fingerprint, :trigger] and &1.outcome != "untreated"))
    |> case do
      nil ->
        nil

      s ->
        "a similar incident (#{String.slice(s.incident_id, 0, 8)}, same #{s.match}) was " <>
          "#{phrase(s.outcome)} last time"
    end
  end

  defp phrase("kept"), do: "healed and kept"
  defp phrase("rolled_back"), do: "rolled back"
  defp phrase("frozen"), do: "frozen (rollback failed or interrupted)"
  defp phrase("denied"), do: "denied by the policy gate"
  defp phrase("not_run"), do: "proposed but never run"
  defp phrase(other), do: other

  defp uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end
end
