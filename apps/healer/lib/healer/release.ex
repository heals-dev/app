defmodule Healer.Release do
  @moduledoc """
  Tasks for the release (`MIX_ENV=prod mix release healer`), which has no
  Mix.

  With the release's `eval` (loads the config from the environment,
  `config/runtime.exs`, and starts nothing else):

      bin/healer eval 'Healer.Release.migrate()'
      bin/healer eval 'Healer.Release.seed_approvers()'   # HEALS_APPROVERS_FILE

  With its `rpc`, against the running healer (distribution on loopback
  only, `rel/env.sh.eex`):

      bin/healer rpc 'Healer.Release.health()'   # the container's HEALTHCHECK
      bin/healer rpc 'Healer.Release.doctor()'   # what `heals doctor` reads

  The healer's container runs `migrate/0`, then `seed_approvers/0` if
  `HEALS_APPROVERS_FILE` is set, before it starts the healer
  (`deploy/healer/entrypoint.sh`).
  """

  alias Ecto.Adapters.SQL
  alias Healer.Approvals.Approvers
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
  Adds the approvers of `heals init`'s `approvers.json` (the file
  `HEALS_APPROVERS_FILE` names) that the healer doesn't have yet, each
  with its personal token as only its hash
  (`Healer.Approvals.Approvers.import_token/2`). An approver that exists
  is left as it is, so a token revoked or an approver changed since is
  never brought back. A file that can't be read, or an entry that isn't
  valid, raises: the container doesn't start.

  Starts only the database connection and the intent log writer (as `mix
  healer.approvers` does), so it runs before the healer starts. Prints
  one line per approver and returns them.
  """
  @spec seed_approvers(String.t() | nil, (String.t() -> any())) :: [{String.t(), atom()}]
  def seed_approvers(path \\ System.get_env("HEALS_APPROVERS_FILE"), print \\ &IO.puts/1)

  def seed_approvers(nil, _print), do: []

  def seed_approvers(path, print) do
    entries =
      case path |> File.read!() |> JSON.decode!() do
        %{"version" => 1, "approvers" => list} when is_list(list) -> list
        _ -> raise ArgumentError, "#{path}: not a heals init approvers file (version 1)"
      end

    Application.load(@app)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    started(Healer.Repo.start_link(pool_size: 2))
    started(IntentLog.start_link([]))

    for entry <- entries do
      id = entry["id"]

      case Approvers.import_token(id, import_opts(entry)) do
        {:ok, _} ->
          print.("approver #{id}: added, with its personal token")
          {id, :added}

        {:error, :exists} ->
          print.("approver #{id}: exists, left as it is")
          {id, :exists}

        {:error, why} ->
          raise ArgumentError, "#{path}: approver #{inspect(id)}: #{why}"
      end
    end
  end

  defp import_opts(entry) do
    b64 = fn v ->
      case is_binary(v) && Base.decode64(v) do
        {:ok, bin} -> bin
        _ -> nil
      end
    end

    [
      by: "heals-init",
      name: entry["name"],
      roles: entry["roles"],
      credential: entry["credential"],
      salt: b64.(entry["salt"]),
      hash: b64.(entry["hash"]),
      iterations: entry["iterations"]
    ]
  end

  defp started({:ok, _pid}), do: :ok
  defp started({:error, {:already_started, _pid}}), do: :ok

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

  @doc """
  `heals doctor --smoke`: asks a connected probe of `patient` a read-only
  question (`vm`, `Healer.Introspect`), a round trip over the probe link
  that changes nothing. Printed as one line of JSON and returned.
  """
  @spec smoke(String.t(), (String.t() -> any())) :: map()
  def smoke(patient, print \\ &IO.puts/1) when is_binary(patient) do
    result =
      case Healer.Introspect.query(patient, "vm", %{}, 5_000) do
        {:ok, vm} ->
          %{
            "ok" => true,
            "patient" => patient,
            "otp_release" => vm["otp_release"],
            "uptime_ms" => vm["uptime_ms"]
          }

        {:error, why} ->
          %{"ok" => false, "patient" => patient, "error" => inspect(why)}
      end

    print.(JSON.encode!(result))
    result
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
