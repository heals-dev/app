defmodule Healer.Learning.CLI do
  @moduledoc """
  The operator's commands for learning, as text: `mix healer.learning ...`,
  or `Healer.Learning.CLI.run(["candidates"]) |> IO.puts()` in a remote
  shell of a release.

      candidates [pending|promoted|rejected]
      promote <candidate-id> --by <name>
      reject <candidate-id> --by <name> [--reason <text>]
      retire <runbook-name> --by <name>
      runbooks
      report <incident-id>
      similar <incident-id | text...> [--limit n]

  `run/1` returns `{:ok, text}` or `{:error, text}`.
  """

  alias Healer.Learning
  alias Healer.Learning.Scribe

  @usage """
  usage: mix healer.learning <command>

    candidates [pending|promoted|rejected]   runbook candidates
    promote <candidate-id> --by <name>        promote to a learned runbook (assist)
    reject <candidate-id> --by <name> [--reason <text>]
    retire <runbook-name> --by <name>         a database runbook never matches again
    runbooks                                  every runbook and its record
    report <incident-id>                      the post-incident report (Markdown)
    similar <incident-id | text...> [--limit n]
  """

  @spec run([String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  def run(argv) do
    {opts, args, _bad} =
      OptionParser.parse(argv, strict: [by: :string, reason: :string, limit: :integer])

    command(args, opts)
  end

  defp command(["candidates" | state], _opts) do
    case Learning.candidates(List.first(state) || "pending") do
      [] -> {:ok, "No candidates."}
      list -> {:ok, Enum.map_join(list, "\n", &candidate/1)}
    end
  end

  defp command(["promote", id], opts) do
    case Learning.promote(id, by: opts[:by]) do
      {:ok, rb} -> {:ok, "Promoted: #{rb.name} (#{rb.state}), by #{rb.promoted_by}."}
      {:error, why} -> {:error, "Not promoted: #{inspect(why)}."}
    end
  end

  defp command(["reject", id], opts) do
    case Learning.reject(id, by: opts[:by], reason: opts[:reason]) do
      {:ok, c} -> {:ok, "Rejected: #{c.id}, by #{c.decided_by}."}
      {:error, why} -> {:error, "Not rejected: #{inspect(why)}."}
    end
  end

  defp command(["retire", name], opts) do
    case Learning.retire(name, by: opts[:by]) do
      {:ok, rb} -> {:ok, "Retired: #{rb.name}."}
      {:error, why} -> {:error, "Not retired: #{inspect(why)}."}
    end
  end

  defp command(["runbooks"], _opts) do
    rows =
      Enum.map(Learning.runbooks(), fn r ->
        rate = if r.success_rate, do: "#{round(r.success_rate * 100)}%", else: "-"

        "#{r.name}  [#{r.origin}, #{r.where}, #{r.state}]  runs #{r.runs}: kept #{r.kept}, " <>
          "rolled back #{r.rolled_back}, failed #{r.failed}, success #{rate}; " <>
          "last: #{if r.last == [], do: "-", else: Enum.join(r.last, " ")}"
      end)

    {:ok, Enum.join(rows, "\n")}
  end

  defp command(["report", id], _opts) do
    case Learning.report(id) do
      {:ok, md} -> {:ok, md}
      {:error, why} -> {:error, "No report: #{inspect(why)}."}
    end
  end

  defp command(["similar" | words], opts) when words != [] do
    case Learning.similar(Enum.join(words, " "), opts[:limit] || 5) do
      [] ->
        {:ok, "No similar incidents."}

      list ->
        {:ok,
         Enum.map_join(list, "\n", fn s ->
           "#{s.incident_id}  #{s.match} #{s.score}  #{s.outcome}  " <>
             "#{Scribe.code(s.patient)} #{Scribe.code(s.kind)} #{Scribe.code(s.source)} " <>
             "#{Scribe.code(s.subject || "-")}  first seen #{DateTime.to_iso8601(s.first_seen_at)}"
         end)}
    end
  end

  defp command(_args, _opts), do: {:error, @usage}

  defp candidate(c) do
    steps = Enum.map_join(c.steps, ", ", &"#{&1["remedy"]} #{Jason.encode!(&1["params"])}")

    "#{c.id}  #{c.state}  #{Scribe.code(c.patient)} #{Scribe.code(c.kind)} " <>
      "#{Scribe.code(c.source)} #{Scribe.code(c.subject || "-")}\n" <>
      "    steps: #{Scribe.code(steps)}; executor #{Scribe.code(c.executor)}; " <>
      "senders #{Scribe.code(Enum.join(c.senders, ","))}; level #{c.level}; " <>
      "reversible #{c.reversible}; kept #{c.kept_count}x; evidence #{length(c.evidence)} incident(s)" <>
      if(c.decided_by, do: "; decided by #{Scribe.code(c.decided_by)}", else: "")
  end
end
