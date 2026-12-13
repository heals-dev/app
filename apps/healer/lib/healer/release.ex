defmodule Healer.Release do
  @moduledoc """
  Tasks for the release (`MIX_ENV=prod mix release healer`), which has no
  Mix.

  With the release's `eval` (loads the config from the environment,
  `config/runtime.exs`, and starts nothing else):

      bin/healer eval 'Healer.Release.migrate()'

  With its `rpc`, against the running healer (distribution on loopback
  only, `rel/env.sh.eex`):

      bin/healer rpc 'Healer.Release.health()'   # the container's HEALTHCHECK
      bin/healer rpc 'Healer.Release.doctor()'   # what `heals doctor` reads

  The healer's container runs `migrate/0` before it starts the healer
  (`deploy/healer/entrypoint.sh`).
  """

  alias Ecto.Adapters.SQL
  alias Healer.Healing.{IntentLog, Signer}

  @app :healer

  @doc "Runs every pending migration of every repo."
  @spec migrate() :: :ok
  def migrate do
    Application.load(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    :ok
  end

  @doc """
  Whether the running healer is healthy: its supervisor is up and the
  database answers. Raises otherwise, so `bin/healer rpc` exits non-zero.
  """
  @spec health() :: :ok
  def health do
    if Process.whereis(Healer.Supervisor) == nil, do: raise("the healer is not running")

    case database() do
      :ok -> :ok
      {:error, why} -> raise "the database does not answer: #{why}"
    end
  end

  @doc """
  What `heals doctor` checks inside the healer, printed as one line of JSON
  (and returned as a map): the database, the intent log's chain and head,
  the kill switch, the signing key, the connected probes, and the
  listeners' addresses and whether each has TLS. Nothing secret.
  """
  @spec doctor((String.t() -> any())) :: map()
  def doctor(print \\ &IO.puts/1) do
    report = %{
      "database" => result(database()),
      "intent_log" => intent_log(),
      "kill_switch" => Application.fetch_env!(@app, :healing)[:kill_switch] == true,
      "signing_key" => Signer.ready?(),
      "probes" => probes(),
      "listeners" => %{
        "probe_link" => listener(:probe_link),
        "http_ingest" => listener(:http_ingest),
        "approvals_api" => listener(:approvals_api)
      }
    }

    print.(JSON.encode!(report))
    report
  end

  defp database do
    case SQL.query(Healer.Repo, "SELECT 1", []) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, Exception.message(e)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, inspect(reason)}
  end

  defp intent_log do
    case IntentLog.verify() do
      :ok ->
        %{seq: seq, hash: hash} = IntentLog.head()
        %{"ok" => true, "seq" => seq, "head" => Base.encode16(hash, case: :lower)}

      {:error, why} ->
        %{"ok" => false, "error" => inspect(why)}
    end
  rescue
    e -> %{"ok" => false, "error" => Exception.message(e)}
  catch
    :exit, reason -> %{"ok" => false, "error" => inspect(reason)}
  end

  defp probes do
    for p <- Healer.Introspect.probes() do
      %{
        "patient" => p.patient,
        "kind" => to_string(p[:probe_kind]),
        "connected_at" => p[:connected_at] && to_string(p[:connected_at])
      }
    end
  end

  defp listener(name) do
    cfg = Application.get_env(@app, name, [])
    ip = cfg[:ip] && cfg[:ip] |> :inet.ntoa() |> to_string()
    %{"ip" => ip, "port" => cfg[:port], "tls" => cfg[:tls] != nil}
  end

  defp result(:ok), do: %{"ok" => true}
  defp result({:error, why}), do: %{"ok" => false, "error" => why}
end
