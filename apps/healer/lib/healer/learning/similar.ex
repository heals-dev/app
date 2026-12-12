defmodule Healer.Learning.Similar do
  @moduledoc """
  Past incidents like this one, with how they ended. Deterministic, in three
  tiers, best first:

  1. `fingerprint`: the same patient and fingerprint (so the same kind,
     source and subject), score 1.0;
  2. `trigger`: the same patient, kind and source, another subject, score
     0.8;
  3. `text`: token similarity (Jaccard over lower-cased words of kind,
     source and subject) with any recent incident, score 0.7 × similarity,
     at least `min_score` (default 0.3 similarity).

  Bounded: only incidents first seen in the last `window_days` (default 30),
  tiers 1 and 2 at most `limit` rows each, tier 3 over the `scan` most recent
  incidents (default 500), every query with a `timeout_ms` (default 2 s), a
  `limit` of at most #{20}, and text input cut to #{1_024} bytes and #{64}
  words. Config: `config :healer, :learning, similar: [...]`.

  Postgres's `pg_trgm` would do tier 3 in the database. It is not used: it is
  an extension that a managed database may not offer, and a bounded scan in
  Elixir is enough for the number of incidents one healer sees.

  An incident's outcome is its latest treatment's: `kept`, `rolled_back`,
  `frozen` (rollback failed or interrupted), `denied`, `not_run` (proposed,
  never approved), `in_progress`, or `untreated`.
  """

  import Ecto.Query

  alias Healer.Healing.Treatment
  alias Healer.Incidents.Incident
  alias Healer.LogText
  alias Healer.Repo

  @max_limit 20
  @text_bytes 1_024
  @max_tokens 64

  @type result :: %{
          incident_id: Ecto.UUID.t(),
          patient: String.t(),
          kind: String.t(),
          source: String.t(),
          subject: String.t() | nil,
          fingerprint: String.t(),
          first_seen_at: DateTime.t(),
          match: :fingerprint | :trigger | :text,
          score: float(),
          outcome: String.t()
        }

  @doc "Past incidents like `incident` (or like a text), best first."
  @spec find(Incident.t() | String.t(), pos_integer()) :: [result()]
  def find(incident_or_text, limit \\ 5)

  def find(%Incident{} = i, limit) do
    limit = clamp(limit)
    since = since()

    exact =
      tier(
        from(p in Incident,
          where:
            p.patient == ^i.patient and p.fingerprint == ^i.fingerprint and p.id != ^i.id and
              p.first_seen_at > ^since
        ),
        limit,
        :fingerprint,
        1.0
      )

    trigger =
      tier(
        from(p in Incident,
          where:
            p.patient == ^i.patient and p.kind == ^i.kind and p.source == ^i.source and
              p.fingerprint != ^i.fingerprint and p.first_seen_at > ^since
        ),
        limit,
        :trigger,
        0.8
      )

    found = exact ++ trigger
    seen = MapSet.new([i.id | Enum.map(found, & &1.incident_id)])
    text = if length(found) >= limit, do: [], else: text(tokens(i), seen, since, limit)

    (found ++ text) |> Enum.take(limit) |> with_outcomes()
  end

  def find(text, limit) when is_binary(text) do
    limit = clamp(limit)

    text
    |> LogText.cap(@text_bytes)
    |> words()
    |> text(MapSet.new(), since(), limit)
    |> with_outcomes()
  end

  @doc """
  The most recent past incident of the same patient with a treatment: the
  same fingerprint first, else the same kind and source. Only incidents with
  a treatment are queried, so untreated ones, however many and however
  recent, can't hide it. Nil when there is none.
  """
  @spec latest_treated(Incident.t()) :: result() | nil
  def latest_treated(%Incident{} = i) do
    since = since()

    exact =
      from(p in Incident,
        as: :p,
        where:
          p.patient == ^i.patient and p.fingerprint == ^i.fingerprint and p.id != ^i.id and
            p.first_seen_at > ^since
      )

    trigger =
      from(p in Incident,
        as: :p,
        where:
          p.patient == ^i.patient and p.kind == ^i.kind and p.source == ^i.source and
            p.fingerprint != ^i.fingerprint and p.first_seen_at > ^since
      )

    Enum.find_value([{exact, :fingerprint, 1.0}, {trigger, :trigger, 0.8}], fn {q, match, score} ->
      q
      |> where([p], exists(from(t in Treatment, where: t.incident_id == parent_as(:p).id)))
      |> tier(1, match, score)
      |> with_outcomes()
      |> List.first()
    end)
  end

  defp tier(query, limit, match, score) do
    query
    |> order_by([p], desc: p.first_seen_at)
    |> limit(^limit)
    |> Repo.all(timeout: cfg(:timeout_ms, 2_000))
    |> Enum.map(&result(&1, match, score))
  end

  defp text(tokens, seen, since, limit) do
    if MapSet.size(tokens) == 0, do: [], else: scan(tokens, seen, since, limit)
  end

  defp scan(tokens, seen, since, limit) do
    min = cfg(:min_score, 0.3)

    from(p in Incident,
      where: p.first_seen_at > ^since,
      order_by: [desc: p.first_seen_at],
      limit: ^cfg(:scan, 500)
    )
    |> Repo.all(timeout: cfg(:timeout_ms, 2_000))
    |> Enum.reject(&MapSet.member?(seen, &1.id))
    |> Enum.map(&{&1, jaccard(tokens, tokens(&1))})
    |> Enum.filter(fn {_p, j} -> j >= min end)
    |> Enum.sort_by(fn {p, j} -> {-j, -DateTime.to_unix(p.first_seen_at, :microsecond)} end)
    |> Enum.take(limit)
    |> Enum.map(fn {p, j} -> result(p, :text, Float.round(0.7 * j, 3)) end)
  end

  defp result(p, match, score),
    do: %{
      incident_id: p.id,
      patient: p.patient,
      kind: p.kind,
      source: p.source,
      subject: p.subject,
      fingerprint: p.fingerprint,
      first_seen_at: p.first_seen_at,
      match: match,
      score: score * 1.0
    }

  defp with_outcomes([]), do: []

  defp with_outcomes(results) do
    ids = Enum.map(results, & &1.incident_id)
    outcomes = outcomes(ids)
    Enum.map(results, &Map.put(&1, :outcome, Map.get(outcomes, &1.incident_id, "untreated")))
  end

  @doc "Each incident's outcome, by its latest treatment."
  @spec outcomes([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => String.t()}
  def outcomes(ids) do
    from(t in Treatment,
      where: t.incident_id in ^ids,
      order_by: [asc: t.inserted_at],
      select: {t.incident_id, t.state}
    )
    |> Repo.all(timeout: cfg(:timeout_ms, 2_000))
    |> Map.new(fn {id, state} -> {id, outcome(state)} end)
  end

  @doc "A treatment state as an outcome."
  @spec outcome(String.t()) :: String.t()
  def outcome("kept"), do: "kept"
  def outcome("rolled_back"), do: "rolled_back"
  def outcome(s) when s in ["rollback_failed", "interrupted"], do: "frozen"
  def outcome("denied"), do: "denied"
  def outcome(s) when s in ["awaiting_approval", "suggested", "expired", "void"], do: "not_run"
  def outcome(_s), do: "in_progress"

  defp tokens(%Incident{} = i), do: words(Enum.join([i.kind, i.source, i.subject || ""], " "))

  # Lower-cased words of two or more letters or digits, at most @max_tokens.
  defp words(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    |> Enum.filter(&(String.length(&1) >= 2))
    |> Enum.uniq()
    |> Enum.take(@max_tokens)
    |> MapSet.new()
  end

  defp jaccard(a, b) do
    union = MapSet.size(MapSet.union(a, b))
    if union == 0, do: 0.0, else: MapSet.size(MapSet.intersection(a, b)) / union
  end

  defp clamp(n) when is_integer(n) and n >= 1, do: min(n, @max_limit)
  defp clamp(_n), do: 5

  defp since, do: DateTime.add(DateTime.utc_now(), -cfg(:window_days, 30) * 86_400, :second)

  defp cfg(key, default),
    do: (Application.get_env(:healer, :learning, [])[:similar] || [])[key] || default
end
