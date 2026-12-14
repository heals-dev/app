defmodule Healer.Healing.PolicyFile do
  @moduledoc """
  The healing policy file (`HEALS_POLICY_FILE`, `config :healer,
  :policy_file`): runbooks, security signal rules, per-patient modes and the
  quiet period of a released healer, in JSON, without rebuilding its image.
  Read when the healer starts (`load/0`), and again when an approver with
  the `policy_reload` role asks (`reload/1`, `POST /v1/policy/reload`,
  `heals policy reload`): a reload puts a newly signed file in force
  without a restart, or is refused and changes nothing.

      {
        "runbooks": [
          {
            "name": "checkout/crash_loop_after_deploy",
            "patient": "checkout",
            "kind": "crash",
            "source": "deployment/checkout",
            "executor": "probe:k8s",
            "senders": ["probe:k8s"],
            "reason": "checkout is crash-looping: return the deployment to its previous revision.",
            "steps": [{"remedy": "rollback_rollout", "params": {"workload": "{{source}}"}}]
          }
        ],
        "security_signals": [{"sender": "ingest:falco"}],
        "modes": {"checkout": "autopilot"},
        "quiet_after_ms": 300000
      }

  Every key is optional, at the top and in each entry where the compiled-in
  form has a default. The keys mirror the compiled-in config one to one:

    * `runbooks`: `config :healer, :runbooks` (`Healer.Healing.Runbooks`),
      each with `name`, `patient` (`"*"` for any patient, the config's
      `:any`), `kind` or `contract`, and optionally `source`, `subject`,
      `namespace`, `reason`, `executor` (`"patient"`, `"probe"`,
      `"patient:<name>"` or `"probe:<id>"`), `senders` (`"patient"`,
      `"probe"`, `"ingest"` or exact `patient:`, `probe:` and `ingest:`
      principals) and `steps` (1 to #{8}, each `remedy` and optionally
      `params`, an object of at most #{4_096} bytes of JSON whose strings
      use only the placeholders `{{patient}}`, `{{kind}}`, `{{source}}`,
      `{{subject}}` and `{{namespace}}`). Names are unique, and
      `heals/smoke` is the built-in smoke runbook's.
    * `security_signals`: `:healing` `security_signals`
      (`Healer.Healing.Security`): `sender`, and optionally `sources` and
      `kinds`.
    * `modes`: `:healing` `modes`: patient to `observe`, `assist` or
      `autopilot`. Patients it doesn't name have the default mode
      (`HEALS_AUTONOMY`); the kill switch still wins.
    * `quiet_after_ms`: `:triage` `quiet_after_ms`: an incident with no new
      signal for this long is closed (#{1_000} to #{86_400_000}).

  A key the file has replaces the compiled-in value whole (the file's
  `runbooks` replace the compiled-in list, so its sample runbooks don't
  apply); a key it leaves out keeps it. The built-in `heals/smoke`
  runbook, learned runbooks in the database and ingest tokens with
  `security: true` are not affected.

  The file is checked as the compiled-in config is, and more strictly: a
  regular file (a link to one is followed, as a Kubernetes ConfigMap
  mount is) of at most #{1_048_576} bytes, JSON (no key twice in one
  object), only the keys above, every value of the right type and within
  its bounds, then `Healer.Healing.Runbooks.check/1` on each runbook and
  `Healer.Healing.Security.check_rule/1` on each rule. The first problem
  stops the healer, with a message that names the file and the JSON path
  (`runbooks[2].executor`) and never a value from it. Nothing creates an
  atom: values map through fixed tables.

  ## Signed

  The healer takes the file only signed by the operator's policy key
  (`Healer.Healing.PolicySignature`): `HEALS_POLICY_PUBKEY` names the
  public key it pins, and `<file>.sig` must hold a valid signature of the
  file's exact bytes by that key. A missing key, a missing or malformed
  signature, a signature by another key, or one that doesn't verify stops
  the healer, as a bad file does. There is no way to take an unsigned
  file. The signature is checked on the bytes read once, before they are
  parsed; `verified/3` (bytes, signature, pinned key to the checked
  policy) is all a reload would need.

  Once the policy is in force, `record/0` writes one `policy_loaded`
  entry to the intent log: the file's path and SHA-256 (hex), the SHA-256
  of the key that signed it (`signed_by`) and its `key_id`, how many
  runbooks, security rules and modes it holds (for the keys it has), and
  the runbooks' names; nothing else of its contents.

  `verified/3` is apart from `apply/1` (putting it in force).
  """

  require Logger

  alias Healer.Healing.{IntentLog, PolicySignature, Runbooks, Security, Signer, Smoke}
  alias Healer.Ingest.{Limits, Throttle}
  alias Healer.LogText

  @max_file_bytes 1_048_576
  @max_runbooks 1_000
  @max_modes 10_000
  @max_steps 8
  @max_senders 16
  @remedy_bytes 64
  @text_bytes 255
  @namespace_bytes 253
  @min_quiet 1_000
  @max_quiet 86_400_000
  @key {__MODULE__, :loaded}
  @compiled {__MODULE__, :compiled}
  @settings [:runbooks, :security_signals, :modes, :quiet_after_ms]

  @top ~w(runbooks security_signals modes quiet_after_ms)
  @runbook_keys ~w(name patient kind source subject contract namespace reason executor senders steps)
  @step_keys ~w(remedy params)
  @rule_keys ~w(sender sources kinds)
  @rule_atoms %{"sender" => :sender, "sources" => :sources, "kinds" => :kinds}
  @modes %{"observe" => :observe, "assist" => :assist, "autopilot" => :autopilot}
  @kinds %{"patient" => :patient, "probe" => :probe, "ingest" => :ingest}
  @placeholders ~w(patient kind source subject namespace)

  @typedoc """
  A checked policy: each key nil when the file leaves it out.
  """
  @type t :: %{
          sha256: String.t(),
          signed_by: String.t(),
          key_id: String.t(),
          runbooks: [map()] | nil,
          security_signals: [map()] | nil,
          modes: %{String.t() => :observe | :assist | :autopilot} | nil,
          quiet_after_ms: pos_integer() | nil
        }

  @doc "The most bytes the file may hold."
  @spec max_file_bytes() :: pos_integer()
  def max_file_bytes, do: @max_file_bytes

  @doc """
  Reads, checks and puts in force the file `config :healer, :policy_file`
  names, if any. Raises `ArgumentError` naming the file and the problem,
  so a bad file stops the healer from starting.
  """
  @spec load() :: :ok
  def load do
    case Application.get_env(:healer, :policy_file) do
      nil ->
        :persistent_term.erase(@key)
        :ok

      path when is_binary(path) ->
        pub = Application.get_env(:healer, :policy_pubkey)

        case read(path, pub) do
          {:ok, policy} ->
            # What a key the file leaves out falls back to, now and at
            # every reload.
            :persistent_term.put(@compiled, current())
            apply(policy)
            summary = summary(path, policy)
            :persistent_term.put(@key, summary)

            Logger.info(
              "healer: policy file #{path} (sha256 #{policy.sha256}, signed by " <>
                "#{PolicySignature.short(policy.signed_by)}): #{text(summary)}"
            )

          {:error, why} ->
            raise ArgumentError, "policy file #{path}: #{why}"
        end

      _other ->
        raise ArgumentError, "policy_file must be a path"
    end
  end

  @doc """
  Reads the file at `path`, its signature (`<path>.sig`) and the policy
  public key at `pub` (`HEALS_POLICY_PUBKEY`), and checks them
  (`verified/3`).
  """
  @spec read(Path.t(), Path.t() | nil) :: {:ok, t()} | {:error, String.t()}
  def read(path, pub) do
    with {:ok, public} <- PolicySignature.read_public(pub, Signer.public()),
         {:ok, bytes} <- read_bytes(path),
         {:ok, sig} <- PolicySignature.read_sig(path) do
      verified(bytes, sig, public)
    end
  end

  @doc """
  The policy in the file's `bytes`, if `sig` (its `.sig` file's bytes) is a
  valid signature of them by the pinned key `public`
  (`PolicySignature.read_public/2`): verified first, then checked
  (`parse/1`). `{:ok, policy}` with `signed_by` (the key's SHA-256) and
  `key_id`, or `{:error, why}`.
  """
  @spec verified(binary(), binary(), PolicySignature.public()) ::
          {:ok, t()} | {:error, String.t()}
  def verified(bytes, sig, public) do
    with :ok <- PolicySignature.verify(bytes, sig, public),
         {:ok, policy} <- parse(bytes) do
      {:ok, Map.merge(policy, %{signed_by: public.sha256, key_id: public.key_id})}
    end
  end

  # A regular file (after links), read to at most one byte past the bound,
  # so a file that grows after the stat is still refused.
  defp read_bytes(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size > @max_file_bytes ->
        {:error, "larger than #{@max_file_bytes} bytes"}

      {:ok, %{type: :regular}} ->
        bounded_read(path)

      {:ok, %{type: type}} ->
        {:error, "not a regular file (#{type})"}

      {:error, why} ->
        {:error, :file.format_error(why) |> to_string()}
    end
  end

  defp bounded_read(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, @max_file_bytes + 1)) do
      {:ok, bytes} when is_binary(bytes) and byte_size(bytes) > @max_file_bytes ->
        {:error, "larger than #{@max_file_bytes} bytes"}

      {:ok, bytes} when is_binary(bytes) ->
        {:ok, bytes}

      {:ok, :eof} ->
        {:ok, ""}

      {:ok, {:error, why}} ->
        {:error, :file.format_error(why) |> to_string()}

      {:error, why} ->
        {:error, :file.format_error(why) |> to_string()}
    end
  end

  @doc """
  Checks the file's bytes, unsigned (`verified/3` is how the healer reads
  them): `{:ok, policy}`, or `{:error, why}` naming the JSON path of the
  first problem and never a value of the file.
  """
  @spec parse(binary()) :: {:ok, t()} | {:error, String.t()}
  def parse(bytes) when is_binary(bytes) do
    with {:ok, json} <- decode(bytes),
         {:ok, policy} <- policy(json) do
      {:ok, Map.put(policy, :sha256, Base.encode16(:crypto.hash(:sha256, bytes), case: :lower))}
    end
  end

  @doc """
  Puts a checked policy in force: each key the file has replaces the
  compiled-in value; each key it leaves out is the compiled-in value (not
  a previous file's). All four are set at once, under the lock the kill
  switch takes for the same settings (`Healer.Healing.kill_switch/2`), so
  neither undoes the other; nothing here can fail halfway, as the policy
  is checked whole before.
  """
  @spec apply(t()) :: :ok
  def apply(policy) do
    base = :persistent_term.get(@compiled, nil) || current()
    eff = Map.new(@settings, fn k -> {k, if(policy[k] == nil, do: base[k], else: policy[k])} end)

    :global.trans(
      {{Healer.Healing, :kill_switch}, self()},
      fn ->
        healing =
          Application.get_env(:healer, :healing, [])
          |> Keyword.put(:security_signals, eff.security_signals)
          |> Keyword.put(:modes, eff.modes)

        triage =
          Application.get_env(:healer, :triage, [])
          |> Keyword.put(:quiet_after_ms, eff.quiet_after_ms)

        Application.put_env(:healer, :runbooks, eff.runbooks)
        Application.put_env(:healer, :healing, healing)
        Application.put_env(:healer, :triage, triage)
      end,
      [node()]
    )

    :ok
  end

  # The four settings as they are now (before a file is applied at start:
  # the compiled-in ones).
  defp current do
    healing = Application.get_env(:healer, :healing, [])

    %{
      runbooks: Application.get_env(:healer, :runbooks, []),
      security_signals: Keyword.get(healing, :security_signals, []),
      modes: Keyword.get(healing, :modes, %{}),
      quiet_after_ms: Application.get_env(:healer, :triage, [])[:quiet_after_ms]
    }
  end

  @doc """
  Reads the policy file again and puts it in force, without a restart
  (the approvals API's `POST /v1/policy/reload`, the `policy_reload`
  role). `by:` who asked (required), `channel:` how.

  The file, its signature and the pinned public key are read as at start
  (the same paths, bounds and checks, `read/2` and `verified/3`), and the
  security rules are bounded with the ingest tokens' (`Security.check/1`).
  It is refused, and the policy in force kept, when anything fails, when
  there was no policy file at start, or when the public key is not the
  one the healer pinned at start (a new key needs a restart, which is
  seen). The same bytes as the policy in force: `{:ok, :unchanged,
  summary}`, nothing written. Otherwise `policy_reloaded` is written to
  the intent log (the old and new SHA-256, the signing key, the counts and
  runbook names, who asked), and only then is the policy applied
  (`apply/1`): `{:ok, :reloaded, summary}`. A refusal is written as
  `policy_reload_refused` (who asked, the reason, never the file's
  contents), at most #{5} at once and one a minute after that for each
  approver; the rest are logged only.

  Treatments already proposed or running keep their signed steps; new
  incidents and proposals use the new policy, and an open incident keeps
  the quiet period it started with until it closes. A pending approval
  whose runbook changed is void, as for any runbook change. Learned
  runbooks, the smoke runbook, the kill switch and ingest tokens are not
  affected. One reload at a time.
  """
  @spec reload(keyword()) ::
          {:ok, :reloaded | :unchanged, map()} | {:error, String.t()}
  def reload(opts) do
    by = LogText.cap(to_string(opts[:by] || ""), 64)
    channel = LogText.cap(to_string(opts[:channel] || "iex"), 64)

    if by == "" do
      {:error, "who asked is required (by:)"}
    else
      :global.trans({{__MODULE__, :reload}, self()}, fn -> reload(by, channel) end, [node()])
    end
  end

  defp reload(by, channel) do
    path = Application.get_env(:healer, :policy_file)

    with {:ok, old} <- in_force(path),
         {:ok, policy} <- read(path, Application.get_env(:healer, :policy_pubkey)),
         :ok <- same_key(old, policy),
         :ok <- security_bound(policy) do
      if policy.sha256 == old.sha256,
        do: {:ok, :unchanged, old},
        else: reloaded(path, old, policy, by, channel)
    else
      {:error, why} -> refused(path, why, by, channel)
    end
  end

  defp in_force(path) do
    case loaded() do
      %{file: ^path} = old when is_binary(path) ->
        {:ok, old}

      _ ->
        {:error,
         "no policy file was loaded at start (HEALS_POLICY_FILE): a policy file needs a restart"}
    end
  end

  defp same_key(%{signed_by: fp}, %{signed_by: fp}), do: :ok

  defp same_key(old, new),
    do:
      {:error,
       "the policy public key changed since start (pinned #{PolicySignature.short(old.signed_by)}, " <>
         "now #{PolicySignature.short(new.signed_by)}): a new policy key needs a restart"}

  defp security_bound(%{security_signals: nil}), do: :ok

  defp security_bound(%{security_signals: rules}) do
    case Security.check(rules) do
      :ok -> :ok
      {:error, _why} -> {:error, "security_signals: too many rules with the ingest tokens'"}
    end
  end

  defp reloaded(path, old, policy, by, channel) do
    new = summary(path, policy)

    data =
      record_data(new)
      |> Map.merge(%{old_sha256: old.sha256, by: by, channel: channel})

    case append("policy_reloaded", data) do
      :ok ->
        apply(policy)
        :persistent_term.put(@key, new)

        Logger.warning(
          "healer: policy file #{path} reloaded by #{LogText.quoted(by)}: sha256 " <>
            "#{old.sha256} -> #{new.sha256}, signed by #{PolicySignature.short(new.signed_by)}: " <>
            text(new)
        )

        {:ok, :reloaded, new}

      :error ->
        refused(path, "not recorded in the intent log; the policy in force is kept", by, channel)
    end
  end

  defp refused(path, why, by, channel) do
    why = if is_binary(path), do: "policy file #{path}: #{why}", else: why
    why = LogText.cap(why, 1_024)
    Logger.warning("healer: policy reload by #{LogText.quoted(by)} refused: #{why}")

    if Throttle.take({:policy_reload_refused, by}, 1, 1 / 60, 5, :approvals) == 1,
      do: append("policy_reload_refused", %{by: by, channel: channel, reason: why})

    {:error, why}
  end

  defp append(event, data) do
    case IntentLog.append(nil, event, data) do
      {:ok, _} -> :ok
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  @doc """
  The policy in force (loaded at start, or by the last reload): the file, its SHA-256, how many of each
  it holds (nil for a key it leaves out) and the runbooks' names; nil
  without a policy file.
  """
  @spec loaded() :: map() | nil
  def loaded, do: :persistent_term.get(@key, nil)

  defp record_data(s) do
    %{file: s.file, sha256: s.sha256, signed_by: s.signed_by, key_id: s.key_id}
    |> put_count(:runbooks, s.runbooks)
    |> put_count(:security_signals, s.security_signals)
    |> put_count(:modes, s.modes)
    |> then(&if(s.runbooks, do: Map.put(&1, :runbook_names, s.runbook_names), else: &1))
  end

  @doc """
  Writes the loaded policy to the intent log (`policy_loaded`), once per
  start; nothing without a policy file. Started under the healer's
  supervisor after the intent log: returns `:ignore`, and raises if the
  entry can't be written, so the healer doesn't run a policy it didn't
  record.
  """
  @spec record() :: :ignore
  def record do
    case loaded() do
      nil ->
        :ignore

      s ->
        case IntentLog.append(nil, "policy_loaded", record_data(s)) do
          {:ok, _} ->
            :ignore

          other ->
            raise "policy file #{s.file}: not recorded in the intent log: #{inspect(other)}"
        end
    end
  end

  defp put_count(map, _key, nil), do: map
  defp put_count(map, key, n), do: Map.put(map, key, n)

  defp summary(path, policy) do
    %{
      file: path,
      sha256: policy.sha256,
      signed_by: policy.signed_by,
      key_id: policy.key_id,
      runbooks: count(policy.runbooks),
      runbook_names: Enum.map(policy.runbooks || [], & &1.name),
      security_signals: count(policy.security_signals),
      modes: count(policy.modes),
      quiet_after_ms: policy.quiet_after_ms
    }
  end

  defp count(nil), do: nil
  defp count(v) when is_map(v), do: map_size(v)
  defp count(v) when is_list(v), do: length(v)

  defp text(s) do
    [
      s.runbooks && "#{s.runbooks} runbooks",
      s.security_signals && "#{s.security_signals} security rules",
      s.modes && "#{s.modes} modes",
      s.quiet_after_ms && "quiet after #{s.quiet_after_ms} ms"
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "nothing set; compiled-in values kept"
      parts -> Enum.join(parts, ", ")
    end
  end

  # --- JSON -------------------------------------------------------------------

  # Bounded (depth, values, number length), and no key twice in one object:
  # JSON keeps the last, which would hide the first.
  defp decode(bytes) do
    with :ok <- utf8(bytes),
         :ok <- Limits.check_json(bytes) do
      try do
        case JSON.decode(bytes, nil, object_finish: &object_finish/2) do
          {value, _acc, rest} ->
            if String.trim(rest) == "", do: {:ok, value}, else: {:error, "not JSON"}

          {:error, _} ->
            {:error, "not JSON"}
        end
      catch
        :throw, :duplicate_key ->
          {:error, "not JSON as heals reads it: a key twice in one object"}
      end
    end
  end

  defp utf8(bytes), do: if(String.valid?(bytes), do: :ok, else: {:error, "not UTF-8"})

  defp object_finish(pairs, acc) do
    map = Map.new(pairs)
    if map_size(map) != length(pairs), do: throw(:duplicate_key)
    {map, acc}
  end

  # --- The policy -------------------------------------------------------------

  defp policy(json) when is_map(json) do
    with :ok <- known_keys(json, @top, ""),
         {:ok, runbooks} <- optional(json, "runbooks", &runbooks/1),
         {:ok, rules} <- optional(json, "security_signals", &rules/1),
         {:ok, modes} <- optional(json, "modes", &modes/1),
         {:ok, quiet} <- optional(json, "quiet_after_ms", &quiet/1) do
      {:ok, %{runbooks: runbooks, security_signals: rules, modes: modes, quiet_after_ms: quiet}}
    end
  end

  defp policy(_json), do: {:error, "must be a JSON object"}

  defp optional(json, key, fun) do
    case Map.fetch(json, key) do
      :error -> {:ok, nil}
      {:ok, v} -> fun.(v)
    end
  end

  defp known_keys(map, allowed, at) do
    case map |> Map.keys() |> Enum.sort() |> Enum.find(&(&1 not in allowed)) do
      nil ->
        :ok

      key ->
        {:error, "#{path(at, key)}: unknown key (one of #{Enum.join(allowed, ", ")})"}
    end
  end

  # runbooks[2].executor; a key that isn't a plain name as a JSON string:
  # modes["shop/checkout"].
  defp path(at, key) when is_binary(key) do
    key = LogText.cap(key, 64)

    cond do
      Regex.match?(~r/\A[a-z_][a-z0-9_]*\z/, key) and at == "" -> key
      Regex.match?(~r/\A[a-z_][a-z0-9_]*\z/, key) -> "#{at}.#{key}"
      true -> "#{at}[#{JSON.encode!(key)}]"
    end
  end

  defp path(at, i) when is_integer(i), do: "#{at}[#{i}]"

  defp err(at, why), do: {:error, "#{at}: #{why}"}

  # Each item in order: all of them, or the first error.
  defp each(items, fun) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, i}, {:ok, acc} ->
      case fun.(item, i) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end)
  end

  # --- runbooks ---------------------------------------------------------------

  defp runbooks(list) when is_list(list) and length(list) > @max_runbooks,
    do: err("runbooks", "at most #{@max_runbooks} runbooks")

  defp runbooks(list) when is_list(list) do
    with {:ok, rbs} <- each(list, &runbook(&1, path("runbooks", &2))) do
      case duplicate(rbs) do
        nil ->
          {:ok, rbs}

        [first, second | _] ->
          err(path(path("runbooks", second), "name"), "the same name as runbooks[#{first}]")
      end
    end
  end

  defp runbooks(_list), do: err("runbooks", "must be a list")

  # The indexes of the first name used twice, in order; nil if none is.
  defp duplicate(rbs) do
    rbs
    |> Enum.with_index()
    |> Enum.group_by(fn {rb, _i} -> rb.name end, fn {_rb, i} -> i end)
    |> Map.values()
    |> Enum.filter(&match?([_, _ | _], &1))
    |> Enum.map(&Enum.sort/1)
    |> Enum.min_by(&Enum.at(&1, 1), fn -> nil end)
  end

  defp runbook(rb, at) when is_map(rb) do
    with :ok <- known_keys(rb, @runbook_keys, at),
         {:ok, name} <- name(rb["name"], path(at, "name")),
         {:ok, patient} <- patient(rb["patient"], path(at, "patient")),
         {:ok, trigger} <- trigger(rb, at),
         {:ok, ns} <- opt_text(rb, "namespace", at, @namespace_bytes),
         {:ok, reason} <- opt_text(rb, "reason", at, @text_bytes),
         {:ok, executor} <- executor(rb, at),
         {:ok, senders} <- senders(rb, at),
         {:ok, steps} <- steps(rb["steps"], path(at, "steps")) do
      out =
        %{name: name, patient: patient, steps: steps}
        |> Map.merge(trigger)
        |> put_opt(:namespace, ns)
        |> put_opt(:reason, reason)
        |> put_opt(:executor, executor)
        |> put_opt(:senders, senders)

      # The start-time check of the compiled-in runbooks, on this one.
      # Its message names the runbook by name: said here without it.
      case Runbooks.check([out]) do
        :ok ->
          {:ok, out}

        {:error, _why} ->
          err(
            at,
            "a contract runbook can't name a namespace (namespace or a \"namespace\" param): " <>
              "contract rules count readings of every namespace"
          )
      end
    end
  end

  defp runbook(_rb, at), do: err(at, "must be an object")

  defp put_opt(map, _key, nil), do: map
  defp put_opt(map, key, v), do: Map.put(map, key, v)

  defp name(n, at) do
    cond do
      not text?(n, @text_bytes) -> err(at, "required: a string of 1 to #{@text_bytes} bytes")
      n == Smoke.runbook().name -> err(at, "#{n} is the built-in smoke runbook's name")
      true -> {:ok, n}
    end
  end

  defp patient("*", _at), do: {:ok, :any}

  defp patient(p, at) do
    if text?(p, @text_bytes),
      do: {:ok, p},
      else: err(at, "required: a patient name of 1 to #{@text_bytes} bytes, or \"*\" for any")
  end

  # kind (with optional source and subject), or contract alone.
  defp trigger(rb, at) do
    case {Map.has_key?(rb, "contract"), Map.has_key?(rb, "kind")} do
      {true, _} ->
        cond do
          Enum.any?(~w(kind source subject), &Map.has_key?(rb, &1)) ->
            err(at, "contract runbooks take no kind, source or subject")

          not text?(rb["contract"], @text_bytes) ->
            err(path(at, "contract"), "must be a rule name of 1 to #{@text_bytes} bytes")

          true ->
            {:ok, %{contract: rb["contract"]}}
        end

      {false, false} ->
        err(at, "needs kind (or contract)")

      {false, true} ->
        with {:ok, kind} <- req_text(rb, "kind", at),
             {:ok, source} <- opt_text(rb, "source", at, @text_bytes),
             {:ok, subject} <- opt_text(rb, "subject", at, @text_bytes) do
          {:ok, %{kind: kind} |> put_opt(:source, source) |> put_opt(:subject, subject)}
        end
    end
  end

  defp req_text(map, key, at) do
    if text?(map[key], @text_bytes),
      do: {:ok, map[key]},
      else: err(path(at, key), "must be a string of 1 to #{@text_bytes} bytes")
  end

  defp opt_text(map, key, at, max) do
    case Map.fetch(map, key) do
      :error ->
        {:ok, nil}

      {:ok, v} ->
        if text?(v, max),
          do: {:ok, v},
          else: err(path(at, key), "must be a string of 1 to #{max} bytes")
    end
  end

  # Non-empty UTF-8 (the decoder made sure), within `max` bytes, no
  # control characters.
  defp text?(v, max),
    do:
      is_binary(v) and v != "" and byte_size(v) <= max and
        not String.match?(v, ~r/[\x00-\x1f\x7f]/)

  defp executor(rb, at) do
    case Map.fetch(rb, "executor") do
      :error ->
        {:ok, nil}

      {:ok, v} when v in ["patient", "probe"] ->
        {:ok, Map.fetch!(@kinds, v)}

      {:ok, v} ->
        if exact?(v, ~w(patient probe)),
          do: {:ok, v},
          else:
            err(
              path(at, "executor"),
              ~s(must be "patient", "probe", "patient:<name>" or "probe:<id>")
            )
    end
  end

  defp senders(rb, at) do
    at = path(at, "senders")

    case Map.fetch(rb, "senders") do
      :error ->
        {:ok, nil}

      {:ok, list} when is_list(list) and list != [] and length(list) <= @max_senders ->
        each(list, &sender(&1, path(at, &2)))

      {:ok, _} ->
        err(at, "must be a list of 1 to #{@max_senders} senders")
    end
  end

  defp sender(s, at) do
    cond do
      is_binary(s) and Map.has_key?(@kinds, s) ->
        {:ok, Map.fetch!(@kinds, s)}

      exact?(s, ~w(patient probe ingest)) ->
        {:ok, s}

      true ->
        err(
          at,
          ~s(must be "patient", "probe", "ingest" or a principal "patient:<name>", "probe:<id>", "ingest:<id>")
        )
    end
  end

  # "<kind>:<id>" for one of `kinds`, the id non-empty.
  defp exact?(v, kinds) do
    text?(v, @text_bytes) and
      case String.split(v, ":", parts: 2) do
        [kind, id] -> kind in kinds and id != ""
        _ -> false
      end
  end

  defp steps(list, at) when is_list(list) and list != [] and length(list) <= @max_steps,
    do: each(list, &step(&1, path(at, &2)))

  defp steps(_list, at), do: err(at, "required: a list of 1 to #{@max_steps} steps")

  defp step(st, at) when is_map(st) do
    with :ok <- known_keys(st, @step_keys, at),
         {:ok, remedy} <- remedy(st["remedy"], path(at, "remedy")),
         {:ok, params} <- params(Map.get(st, "params", %{}), path(at, "params")) do
      {:ok, %{remedy: remedy, params: params}}
    end
  end

  defp step(_st, at), do: err(at, "must be an object")

  defp remedy(r, at) do
    if text?(r, @remedy_bytes),
      do: {:ok, r},
      else: err(at, "required: a remedy name of 1 to #{@remedy_bytes} bytes")
  end

  defp params(p, at) when is_map(p) do
    max = Runbooks.max_params_bytes()

    cond do
      byte_size(JSON.encode!(p)) > max ->
        err(at, "more than #{max} bytes of JSON")

      bad = placeholder_error(p, at) ->
        bad

      true ->
        {:ok, p}
    end
  end

  defp params(_p, at), do: err(at, "must be an object")

  # The first string in the params with a placeholder that isn't filled.
  defp placeholder_error(v, at) when is_binary(v) do
    names = Regex.scan(~r/\{\{([^{}]*)\}\}/, v, capture: :all_but_first) |> List.flatten()

    if Enum.all?(names, &(&1 in @placeholders)),
      do: nil,
      else:
        err(
          at,
          "a placeholder other than " <>
            Enum.map_join(@placeholders, ", ", &"{{#{&1}}}")
        )
  end

  defp placeholder_error(v, at) when is_map(v),
    do: v |> Enum.sort() |> Enum.find_value(fn {k, x} -> placeholder_error(x, path(at, k)) end)

  defp placeholder_error(v, at) when is_list(v),
    do:
      v
      |> Enum.with_index()
      |> Enum.find_value(fn {x, i} -> placeholder_error(x, path(at, i)) end)

  defp placeholder_error(_v, _at), do: nil

  # --- security_signals -------------------------------------------------------

  defp rules(list) when is_list(list) do
    max = Security.max_rules()

    if length(list) > max,
      do: err("security_signals", "at most #{max} rules"),
      else: each(list, &rule(&1, path("security_signals", &2)))
  end

  defp rules(_list), do: err("security_signals", "must be a list")

  defp rule(r, at) when is_map(r) do
    with :ok <- known_keys(r, @rule_keys, at) do
      rule = Map.new(r, fn {k, v} -> {Map.fetch!(@rule_atoms, k), v} end)

      case Security.check_rule(rule) do
        :ok -> {:ok, rule}
        {:error, {nil, why}} -> err(at, why)
        {:error, {field, why}} -> err(path(at, Atom.to_string(field)), why)
      end
    end
  end

  defp rule(_r, at), do: err(at, "must be an object")

  # --- modes and quiet_after_ms -----------------------------------------------

  defp modes(map) when is_map(map) and map_size(map) > @max_modes,
    do: err("modes", "at most #{@max_modes} patients")

  defp modes(map) when is_map(map) do
    map
    |> Enum.sort()
    |> each(fn {patient, mode}, _i ->
      at = path("modes", patient)

      cond do
        patient == "*" or not text?(patient, @text_bytes) ->
          err(at, "the key must be a patient name of 1 to #{@text_bytes} bytes")

        not (is_binary(mode) and Map.has_key?(@modes, mode)) ->
          err(at, "must be observe, assist or autopilot")

        true ->
          {:ok, {patient, Map.fetch!(@modes, mode)}}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Map.new(pairs)}
      error -> error
    end
  end

  defp modes(_map), do: err("modes", "must be an object of patient names to modes")

  defp quiet(ms) when is_integer(ms) and ms >= @min_quiet and ms <= @max_quiet, do: {:ok, ms}

  defp quiet(_ms),
    do:
      err(
        "quiet_after_ms",
        "must be a whole number of milliseconds, #{@min_quiet} to #{@max_quiet}"
      )
end
