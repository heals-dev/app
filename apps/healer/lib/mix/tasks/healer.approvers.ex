defmodule Mix.Tasks.Healer.Approvers do
  @shortdoc "Approvers: add, list, personal tokens, OIDC links, revoke, disable"
  @moduledoc """
  The operator's approver commands (`Healer.Approvals.CLI`), against the
  healer's database:

      mix healer.approvers list
      mix healer.approvers add alice --by root --name "Alice" --role 'checkout/*=approve' --role '*=deny'
      mix healer.approvers token alice --by root     # prints the token once
      mix healer.approvers oidc alice --by root --issuer https://idp.example.com --subject 248289761001
      mix healer.approvers revoke alice --by root
      mix healer.approvers disable alice --by root

  Like `mix healer.learning`, it starts only the database connection and the
  intent log writer, so it runs next to a running healer, which reads
  approvers and tokens on every request. A release has no Mix: use
  `Healer.Approvals.CLI.run(argv)` in its remote shell.
  """
  use Mix.Task

  alias Healer.Approvals.CLI
  alias Healer.Healing.IntentLog

  @impl true
  def run(argv) do
    Mix.Task.run("app.config")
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
