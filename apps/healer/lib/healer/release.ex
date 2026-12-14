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

  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias Healer.Approvals.Approvers
  alias Healer.Healing.{IntentLog, PolicyFile, Signer, Smoke, Treatment}
  alias Healer.{Repo, Triage}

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
  the kill switch, the signing key, the connected probes, the policy file
  loaded at start (its path, SHA-256 and counts, null without one:
  `Healer.Healing.PolicyFile`), and the listeners' addresses and whether
  each has TLS. Nothing secret.
  """
  @spec doctor((String.t() -> any())) :: map()
  def doctor(print \\ &IO.puts/1) do
    report = %{
      "database" => result(database()),
      "intent_log" => intent_log(),
      "kill_switch" => Application.fetch_env!(@app, :healing)[:kill_switch] == true,
      "signing_key" => Signer.ready?(),
      "probes" => probes(),
      "policy" => policy(),
      "listeners" => %{
        "probe_link" => listener(:probe_link),
        "http_ingest" => listener(:http_ingest),
        "approvals_api" => listener(:approvals_api)
      }
    }

    print.(JSON.encode!(report))
    report
  end

  defp policy do
    case PolicyFile.loaded() do
      nil ->
        nil

      s ->
        %{
          "file" => s.file,
          "sha256" => s.sha256,
          "signed_by" => s.signed_by,
          "key_id" => s.key_id,
          "runbooks" => s.runbooks,
          "security_signals" => s.security_signals,
          "modes" => s.modes,
          "quiet_after_ms" => s.quiet_after_ms
        }
    end
  end

  @doc """
  `heals doctor --smoke`: a real heal of `patient`, end to end, that changes
  nothing (`Healer.Healing.Smoke`). The healer sends itself the smoke
  signal as `operator:smoke`; it opens an incident, the `heals/smoke`
  runbook proposes `smoke_noop`, the policy gate decides (level 0), the
  linked probe that offers it applies the signed step (the patient's own,
  else a multi-patient probe that serves it, such as heal-k8s:
  `Healer.Healing.Smoke.executor/1`), and the treatment is verified
  through the settle window and kept. Each stage is reported with its time
  since the signal; `ok` only for `kept`.

  Safe by construction: one no-op step, which the probe must offer
  (`HealProbe.Remedy.SmokeNoop`, opt-in); at most one smoke heal of a
  patient per `smoke_interval_ms` (config `:healing`, default 10 minutes);
  the start and the end are written to the intent log (`smoke_started`,
  `smoke_finished`), and the incident is marked by its source,
  `heals/smoke`, and closes when it goes quiet. It still counts toward the
  patient's treatment budget (`:healing`, `limits`).

  Waits at most `timeout_ms` (default 120 s: the grace and settle windows
  come first). Printed as one line of JSON and returned.
  """
  @spec smoke_heal(String.t(), (String.t() -> any()), keyword()) :: map()
  def smoke_heal(patient, print \\ &IO.puts/1, opts \\ []) when is_binary(patient) do
    started = System.monotonic_time(:millisecond)
    at = DateTime.utc_now()

    result =
      with :ok <- smoke_offered(patient),
           :ok <- smoke_allowed(patient),
           {:ok, _} <-
             IntentLog.append(nil, "smoke_started", %{patient: patient, by: "heals doctor"}),
           {:ok, incident} <- Triage.ingest(smoke_signal(patient, at), Smoke.sender()) do
        deadline = started + Keyword.get(opts, :timeout_ms, 120_000)
        r = follow(incident, at, deadline, Keyword.get(opts, :poll_ms, 250))

        {:ok, _} =
          IntentLog.append(nil, "smoke_finished", %{
            patient: patient,
            incident: incident,
            treatment: r["treatment"],
            state: r["state"]
          })

        r
      else
        {:error, why} -> %{"ok" => false, "error" => why}
      end

    result = Map.put(result, "patient", patient)
    print.(JSON.encode!(result))
    result
  end

  # The same rule as the runbook's executor (Smoke.executor/1), so this
  # check and the policy gate can't disagree.
  defp smoke_offered(patient) do
    cond do
      Smoke.executor(patient) != nil ->
        :ok

      Registry.lookup(Healer.SessionRegistry, patient) != [] ->
        {:error,
         "no linked probe of #{patient} offers smoke_noop: add HealProbe.Remedy.SmokeNoop to its remedies, or link heal-k8s with healK8s.offerSmoke"}

      true ->
        {:error, "no probe of #{patient} is linked"}
    end
  end

  # At most one smoke heal of a patient per smoke_interval_ms.
  defp smoke_allowed(patient) do
    interval = Application.fetch_env!(@app, :healing)[:smoke_interval_ms] || 600_000
    now = System.monotonic_time(:millisecond)
    key = {__MODULE__, :smoke, patient}

    case :persistent_term.get(key, nil) do
      last when is_integer(last) and now - last < interval ->
        {:error,
         "a smoke heal of #{patient} ran #{div(now - last, 1000)} s ago; one per #{div(interval, 1000)} s"}

      _ ->
        :persistent_term.put(key, now)
        :ok
    end
  end

  defp smoke_signal(patient, at) do
    {:ok, signal} =
      HealCore.Signal.new(%{
        patient: patient,
        kind: :telemetry,
        source: Smoke.source(),
        severity: :error,
        at: at,
        data: %{"smoke" => true, "by" => "heals doctor"}
      })

    signal
  end

  # A treatment row starts "void" until its proposal is written, so void is
  # an end only at the deadline.
  @terminal ~w(kept rolled_back rollback_failed interrupted denied suggested awaiting_approval expired)

  # The incident's treatment, followed to an end state: each intent log
  # event of it with its time (ms) since the signal.
  defp follow(incident, at, deadline, poll) do
    t =
      Repo.one(
        from t in Treatment,
          where: t.incident_id == ^incident,
          order_by: [desc: t.inserted_at],
          limit: 1
      )

    cond do
      t && t.state in @terminal ->
        smoke_result(incident, at, t)

      System.monotonic_time(:millisecond) >= deadline ->
        r =
          if t, do: smoke_result(incident, at, t), else: %{"incident" => incident, "stages" => []}

        Map.merge(r, %{
          "ok" => false,
          "error" => if(t, do: "timed out in #{t.state}", else: "no treatment was proposed")
        })

      true ->
        Process.sleep(poll)
        follow(incident, at, deadline, poll)
    end
  end

  defp smoke_result(incident, at, t) do
    stages =
      for e <- IntentLog.for_treatment(t.id),
          do: %{"stage" => e.event, "ms" => DateTime.diff(e.at, at, :millisecond)}

    %{
      "ok" => t.state == "kept",
      "incident" => incident,
      "treatment" => t.id,
      "state" => t.state,
      "reason" => t.reason,
      "stages" => [%{"stage" => "signal", "ms" => 0} | stages]
    }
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
