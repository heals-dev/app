defmodule Mix.Tasks.Healer.Learning do
  @shortdoc "Runbook candidates, learned runbooks, incident reports, similar incidents"
  @moduledoc """
  The operator's learning commands (`Healer.Learning.CLI`), against the
  healer's database:

      mix healer.learning candidates
      mix healer.learning promote <candidate-id> --by alice
      mix healer.learning reject <candidate-id> --by alice --reason "too broad"
      mix healer.learning retire <runbook-name> --by alice
      mix healer.learning runbooks
      mix healer.learning report <incident-id>
      mix healer.learning similar <incident-id | text...> [--limit n]

  It starts only the database connection and the intent log writer, not the
  healer: it can run next to a running healer (the intent log takes a lock
  for each entry, and the healer reloads database runbooks within its cache
  time). A release has no Mix: use `Healer.Learning` in its remote shell.
  """
  use Mix.Task

  alias Healer.Healing.IntentLog
  alias Healer.Learning.CLI

  @impl true
  def run(argv) do
    Mix.Task.run("app.config")
    # The commands print their own output; no query logs in it.
    Logger.configure(level: :warning)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    started(Healer.Repo.start_link(pool_size: 2))
    started(IntentLog.start_link([]))

    case CLI.run(argv) do
      {:ok, text} -> Mix.shell().info(text)
      {:error, text} -> Mix.raise(text)
    end
  end

  defp started({:ok, _pid}), do: :ok
  defp started({:error, {:already_started, _pid}}), do: :ok
end
