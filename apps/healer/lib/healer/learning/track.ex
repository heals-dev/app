defmodule Healer.Learning.Track do
  @moduledoc """
  Every runbook's record, config and database alike, read from its
  treatments (the treatments table is the one source, so counts can't drift):
  runs (treatments that ran to an end), kept, rolled back, failed (rollback
  failed or interrupted: the patient froze), the success rate and the last
  outcomes.

  From the record, a learned runbook moves between `assist` and `auto`:

    * **Graduation** to `auto`, only if the operator allows it
      (`config :healer, :learning, auto_after: n`; default `nil`: never),
      after `n` runs in a row, all kept, since its last change of state, each
      of level 2 or less and with every step reversible. The policy gate
      still decides every run (`Healer.Healing.Policy`), and still asks for
      approval at level 3 or for a step that can't be undone
      (`Healer.Healing.Policy.tighten/2`).
    * **Demotion** to `assist` when, of its last `demote_window` runs (default
      5), `demote_after` (default 2) or more were not kept. Logged as a
      warning.

  Both are written to the intent log, signed `heals`. The flapping and
  budget rules of the gate apply as before.
  """

  require Logger

  import Ecto.Query

  alias Healer.Healing.{IntentLog, Treatment}
  alias Healer.Learning.{Candidates, Runbook, Similar}
  alias Healer.LogText
  alias Healer.Repo

  @finished ~w(kept rolled_back rollback_failed interrupted)

  @doc """
  After a treatment ends: graduates or demotes its runbook, if it is a
  learned one. Returns what changed.
  """
  @spec after_run(Treatment.t()) :: :graduated | :demoted | :unchanged
  def after_run(%Treatment{runbook: name}) do
    case Repo.get_by(Runbook, name: name, origin: "learned") do
      %Runbook{state: "auto"} = rb -> maybe_demote(rb)
      %Runbook{state: "assist"} = rb -> maybe_graduate(rb)
      _ -> :unchanged
    end
  end

  defp maybe_demote(rb) do
    window = cfg(:demote_window, 5)
    after_n = cfg(:demote_after, 2)
    bad = rb.name |> runs(nil, window) |> Enum.count(&(&1.state != "kept"))

    if bad >= after_n do
      {:ok, _} =
        IntentLog.append(nil, "runbook_demoted", %{
          runbook: rb.name,
          by: "heals",
          from: "auto",
          to: "assist",
          not_kept: bad,
          of_last: window
        })

      case Candidates.set_state(rb, "assist") do
        {:ok, _} ->
          Logger.warning(
            "learning: #{LogText.quoted(rb.name)} demoted to assist: #{bad} of its last #{window} runs not kept"
          )

          :demoted

        {:error, _changed} ->
          :unchanged
      end
    else
      :unchanged
    end
  end

  defp maybe_graduate(rb) do
    case cfg(:auto_after, nil) do
      n when is_integer(n) and n > 0 ->
        runs = runs(rb.name, rb.state_changed_at, n)

        if length(runs) == n and Enum.all?(runs, &graduates?/1),
          do: graduate(rb, n),
          else: :unchanged

      _ ->
        :unchanged
    end
  end

  defp graduates?(t),
    do:
      t.state == "kept" and (t.level || 4) <= 2 and
        Enum.all?(t.steps, &(&1["reversibility"] == "reversible"))

  defp graduate(rb, n) do
    {:ok, _} =
      IntentLog.append(nil, "runbook_graduated", %{
        runbook: rb.name,
        by: "heals",
        from: "assist",
        to: "auto",
        kept_in_a_row: n
      })

    case Candidates.set_state(rb, "auto") do
      {:ok, _} ->
        Logger.info("learning: #{LogText.quoted(rb.name)} graduated to auto after #{n} kept runs")
        :graduated

      {:error, _changed} ->
        :unchanged
    end
  end

  # A runbook's last `n` finished treatments, newest first, since `since`.
  defp runs(name, since, n) do
    query =
      from t in Treatment,
        where: t.runbook == ^name and t.state in @finished,
        order_by: [desc: t.inserted_at],
        limit: ^n

    query = if since, do: where(query, [t], t.inserted_at > ^since), else: query
    Repo.all(query)
  end

  @doc """
  Every runbook with its record: the config runbooks (origin `human`, state
  `config`), then the database ones (any state).
  """
  @spec runbooks() :: [map()]
  def runbooks do
    config =
      Enum.map(Application.get_env(:healer, :runbooks, []), fn rb ->
        %{name: rb.name, origin: "human", where: "config", state: "config"}
      end)

    db =
      from(r in Runbook, order_by: [asc: r.inserted_at], limit: 1_000)
      |> Repo.all()
      |> Enum.map(&%{name: &1.name, origin: &1.origin, where: "database", state: &1.state})

    names = Enum.map(config ++ db, & &1.name)
    counts = counts(names)

    Enum.map(config ++ db, fn rb ->
      c = Map.get(counts, rb.name, %{})
      runs = Enum.sum(Map.values(c))
      kept = Map.get(c, "kept", 0)

      Map.merge(rb, %{
        runs: runs,
        kept: kept,
        rolled_back: Map.get(c, "rolled_back", 0),
        failed: Map.get(c, "rollback_failed", 0) + Map.get(c, "interrupted", 0),
        success_rate: if(runs == 0, do: nil, else: Float.round(kept / runs, 2)),
        last: rb.name |> runs(nil, 5) |> Enum.map(&Similar.outcome(&1.state))
      })
    end)
  end

  defp counts([]), do: %{}

  defp counts(names) do
    from(t in Treatment,
      where: t.runbook in ^names and t.state in @finished,
      group_by: [t.runbook, t.state],
      select: {t.runbook, t.state, count(t.id)}
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn {rb, state, n}, acc ->
      Map.update(acc, rb, %{state => n}, &Map.put(&1, state, n))
    end)
  end

  defp cfg(key, default),
    do: Keyword.get(Application.get_env(:healer, :learning, []), key, default)
end
