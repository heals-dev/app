defmodule Healer.Healing.Contracts do
  @moduledoc """
  Health contracts as data (`docs/21-health-contracts.md`, ADR-0006): per
  patient glob, a list of named rules over the patient's recent signals and
  vitals. `Healer.Healing.Health` evaluates them; this module reads,
  validates and looks them up.

  Contracts come from `config :healer, :contracts` and, optionally, a JSON
  file (`HEALS_CONTRACTS_FILE`, `config :healer, :contracts_file`): the
  file's contracts go after the config ones. Both are validated when the
  healer starts (`load/0`); a bad contract stops it with a message naming
  the contract, the rule and the field.

      config :healer, :contracts, [
        %{
          patient: "checkout",                 # a glob: "shop-*", "payments/*", "*"
          rules: [
            %{name: "charge_latency", vital: "checkout.charge", agg: :p95, above: 800, window_ms: 120_000},
            %{name: "errors", error_rate: "checkout.charge", above: 0.05, window_ms: 60_000},
            %{name: "queue", vital: "queue_depth", agg: :last, above: 1000},
            %{name: "heartbeat", absent: "heartbeat", window_ms: 60_000},
            %{name: "panics", count: ["crash"], source: "payments", at_least: 3, window_ms: 30_000}
          ]
        }
      ]

  The first contract whose glob covers a patient is its contract. Every
  contract also holds the built-in rules unless it says `builtin: false`;
  a patient no contract covers has the built-in rules only:

    * `failures` (version 0): a `crash` or `supervisor_gave_up` in the
      healing window;
    * `stuck_rollout`: a `vital` signal about `rollout` in the healing
      window, which heal-k8s sends, and sends again every 30 s, while one
      of the patient's deployments has stopped making progress
      (ProgressDeadlineExceeded). A release stuck on a version that never
      runs is degraded even while the old pods still serve.

  ## Rules

  Each rule has a `name` (letters, digits, `_`, `.`, `-`, at most
  #{64} bytes, unique in its contract) and one of:

    * `count: [kinds]`: signals of those kinds (optionally only from
      `source:`, about `subject:`, at or above `min_severity:`) in the window.
    * `vital: name`: readings of a vital (signals of kind `vital` whose
      source is the name; optionally `subject:`), aggregated by `agg:`
      (`last` by default; `min`, `max`, `avg`, `sum`, `count`, `delta`
      (last minus first), `increase` (of a counter, resets allowed), `p50`,
      `p90`, `p95`, `p99`).
    * `growth: name`: shorthand for `vital: name, agg: :delta`, as for a
      mailbox that keeps growing.
    * `error_rate: name`: errors over requests, from readings of the vital
      that carry `count` and `errors`; or `error_rate: %{errors: a, total: b}`
      from two counter vitals.
    * `absent: name`: no reading of the vital in the window is itself the
      failure (a heartbeat that stopped).
    * `adapter: module` (config only, not the JSON file), with `args:`: an
      external engine (`Healer.Healing.Contract.Adapter`), such as OPA.

  and, except for `absent:`, one comparison with a number: `above:` (>),
  `at_least:` (>=), `below:` (<) or `at_most:` (<=). The rule is `:degraded`
  when the comparison holds. A `count:` rule without one is `at_least: 1`.

  Optional on every rule: `window_ms` (#{1_000} to #{900_000}; default the
  healing window), `missing` (what a window without readings is:
  `:healthy` by default, or `:unknown` or `:degraded`), `severity`
  (`warning`, `error` (default) or `critical`) of the signal a breach
  raises (`Healer.Healing.Contract.Watch`), and `senders`: who is expected
  to report the rule's readings, a list (at most #{8}) of `patient` (the
  patient's own probe, the default), `probe` (any operator probe that may
  report for it), `ingest` (any ingest token that may) or an exact principal
  (`"ingest:collector"`, `"probe:k8s"`), as for runbooks. The watch
  evaluates the rule over their readings alone too, so a window empty of
  theirs (a heartbeat that stopped: `absent`, a count that 0 breaches,
  `missing: degraded`) is a breach, whoever else reports the vital. A
  heartbeat that comes through an ingest token or an operator probe must
  name it here.

  Bounds: at most #{256} contracts and #{32} rules a contract. Nothing here
  creates an atom: names, kinds and aggregations are looked up in fixed
  tables.
  """

  alias Healer.Healing.Contract.Rule
  alias Healer.Ingest.Limits
  alias Healer.LogText

  @max_contracts 256
  @max_rules 32
  @name_bytes 64
  @value_bytes 255
  @min_window 1_000
  @max_window 900_000
  @key {__MODULE__, :contracts}

  @builtin "failures"
  @stuck "stuck_rollout"

  defmodule Contract do
    @moduledoc "One validated contract: a patient glob and its rules."
    @enforce_keys [:patient, :rules]
    defstruct [:patient, :rules, source: :config]

    @type t :: %__MODULE__{
            patient: String.t(),
            rules: [Healer.Healing.Contract.Rule.t()],
            source: :config | :file | :default
          }
  end

  @aggs ~w(last min max avg sum count delta increase p50 p90 p95 p99)
  @comparisons [above: :>, at_least: :>=, below: :<, at_most: :<=]
  @missing ~w(healthy unknown degraded)
  @severities ~w(warning error critical)
  @types ~w(count vital growth error_rate absent adapter)

  @rule_keys ~w(name count vital growth error_rate absent adapter args agg source subject
                min_severity severity window_ms missing above at_least below at_most senders)
  @max_rule_senders 8
  @principal_kinds ~w(patient probe ingest)
  @contract_keys ~w(patient rules builtin)

  @doc """
  Reads, validates and installs the configured contracts. Raises
  `ArgumentError` with the first problem, so a bad contract stops the healer
  from starting.
  """
  @spec load() :: :ok
  def load do
    case read() do
      {:ok, contracts} ->
        put(contracts)

      {:error, why} ->
        raise ArgumentError, "health contracts: " <> why
    end
  end

  @doc "The configured contracts, validated: `{:ok, contracts}` or `{:error, why}`."
  @spec read() :: {:ok, [Contract.t()]} | {:error, String.t()}
  def read do
    with {:ok, file} <- file(Application.get_env(:healer, :contracts_file)) do
      validate(Application.get_env(:healer, :contracts, []), file)
    end
  end

  @doc "Installs validated contracts (tests use it to change them)."
  @spec put([Contract.t()]) :: :ok
  def put(contracts) when is_list(contracts), do: :persistent_term.put(@key, contracts)

  @doc "The installed contracts."
  @spec all() :: [Contract.t()]
  def all, do: :persistent_term.get(@key, [])

  @doc """
  Validates contracts given in config (`config`) and from the file
  (`file`, already decoded): `{:ok, contracts}`, or `{:error, why}` naming
  the first bad contract, rule and field.
  """
  @spec validate(term(), term()) :: {:ok, [Contract.t()]} | {:error, String.t()}
  def validate(config, file \\ []) do
    with {:ok, a} <- list(config, :config),
         {:ok, b} <- list(file, :file) do
      if length(a) + length(b) > @max_contracts,
        do: {:error, "at most #{@max_contracts} contracts"},
        else: {:ok, a ++ b}
    end
  end

  @doc """
  The patient's contract: the first whose glob covers it, else the built-in
  one. `healing_window_ms` is the default window.
  """
  @spec for_patient(String.t(), [Contract.t()]) :: Contract.t()
  def for_patient(patient, contracts \\ all()) do
    Enum.find(contracts, &glob_matches?(&1.patient, patient)) || default()
  end

  @doc "The contract of a patient no contract covers: the built-in rules."
  @spec default() :: Contract.t()
  def default, do: %Contract{patient: "*", rules: builtins(), source: :default}

  @doc "The built-in rules: `failures` (`builtin/0`) and `stuck_rollout`."
  @spec builtins() :: [Rule.t()]
  def builtins,
    do: [
      builtin(),
      %Rule{
        name: @stuck,
        type: :count,
        kinds: ["vital"],
        subject: "rollout",
        op: :>=,
        threshold: 1,
        builtin: true
      }
    ]

  @doc "The built-in rule, version 0."
  @spec builtin() :: Rule.t()
  def builtin,
    do: %Rule{
      name: @builtin,
      type: :count,
      kinds: ["crash", "supervisor_gave_up"],
      op: :>=,
      threshold: 1,
      builtin: true
    }

  @doc """
  Whether a patient glob covers a patient: `*` is any run of characters, and
  `name/*` also covers `name`. No regular expressions: a glob is split on
  `*` and its parts found in order.
  """
  @spec glob_matches?(String.t(), String.t()) :: boolean()
  def glob_matches?(glob, patient) when is_binary(glob) and is_binary(patient) do
    (String.ends_with?(glob, "/*") and String.replace_suffix(glob, "/*", "") == patient) or
      parts_match?(String.split(glob, "*"), patient)
  end

  defp parts_match?([exact], patient), do: exact == patient

  defp parts_match?([first | rest], patient) do
    String.starts_with?(patient, first) and
      tail_match?(
        rest,
        binary_part(patient, byte_size(first), byte_size(patient) - byte_size(first))
      )
  end

  defp tail_match?([last], rest), do: String.ends_with?(rest, last)

  defp tail_match?(["" | more], rest), do: tail_match?(more, rest)

  defp tail_match?([part | more], rest) do
    case :binary.match(rest, part) do
      :nomatch ->
        false

      {at, len} ->
        tail_match?(more, binary_part(rest, at + len, byte_size(rest) - at - len))
    end
  end

  # The JSON file, if one is configured.
  defp file(nil), do: {:ok, []}

  defp file(path) when is_binary(path) do
    with {:ok, body} <- read_file(path),
         {:ok, json} <- Limits.decode_json(body) do
      {:ok, json}
    else
      {:error, why} when is_binary(why) -> {:error, "#{path}: #{why}"}
      {:error, why} -> {:error, "#{path}: #{:file.format_error(why)}"}
    end
  end

  defp file(other), do: {:error, "contracts_file must be a path, got #{inspect(other)}"}

  @max_file_bytes 1_048_576

  defp read_file(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > @max_file_bytes ->
        {:error, "larger than #{@max_file_bytes} bytes"}

      {:ok, _} ->
        File.read(path)

      error ->
        error
    end
  end

  defp list(contracts, _origin) when is_list(contracts) and length(contracts) > @max_contracts,
    do: {:error, "at most #{@max_contracts} contracts"}

  defp list(contracts, origin) when is_list(contracts),
    do: each(contracts, &contract(&1, origin), &"#{origin} contract #{&1}#{label(&2)}")

  defp list(_contracts, origin), do: {:error, "#{origin} contracts must be a list"}

  # Validates each item in order: all of them, or the first error, prefixed
  # with where it is (`where.(index, item)`).
  defp each(items, check, where) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, i}, {:ok, acc} ->
      case check.(item) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        {:error, why} -> {:halt, {:error, "#{where.(i, item)}: #{why}"}}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end)
  end

  defp label(c) when is_map(c) do
    case get(c, "patient") do
      p when is_binary(p) -> " (#{inspect(LogText.cap(p, 64))})"
      _ -> ""
    end
  end

  defp label(_c), do: ""

  defp contract(c, origin) when is_map(c) do
    with :ok <- known_keys(c, @contract_keys),
         {:ok, patient} <- patient_glob(get(c, "patient")),
         {:ok, builtin?} <- bool(get(c, "builtin"), true, "builtin"),
         {:ok, rules} <- rules(get(c, "rules"), origin) do
      rules = if builtin?, do: builtins() ++ rules, else: rules

      cond do
        rules == [] ->
          {:error, "no rules (builtin: false and an empty rules list)"}

        dup = duplicate(Enum.map(rules, & &1.name)) ->
          {:error, "rule name #{inspect(dup)} used twice" <> builtin_hint(dup)}

        true ->
          {:ok, %Contract{patient: patient, rules: rules, source: origin}}
      end
    end
  end

  defp contract(_c, _origin), do: {:error, "must be a map"}

  defp builtin_hint(name) when name in [@builtin, @stuck],
    do: " (#{name} is a built-in rule's name)"

  defp builtin_hint(_), do: ""

  defp duplicate(names) do
    names
    |> Enum.frequencies()
    |> Enum.find_value(fn {n, c} -> if c > 1, do: n end)
  end

  defp patient_glob(p) when is_binary(p) do
    if name_like?(p, @value_bytes),
      do: {:ok, p},
      else: {:error, "patient must be a glob of at most #{@value_bytes} bytes"}
  end

  defp patient_glob(:any), do: {:ok, "*"}
  defp patient_glob(_), do: {:error, "patient must be a glob such as \"checkout\" or \"shop-*\""}

  defp rules(nil, _origin), do: {:ok, []}

  defp rules(list, _origin) when is_list(list) and length(list) > @max_rules,
    do: {:error, "at most #{@max_rules} rules"}

  defp rules(list, origin) when is_list(list),
    do: each(list, &rule(&1, origin), &"rule #{&1}#{rule_label(&2)}")

  defp rules(_list, _origin), do: {:error, "rules must be a list"}

  defp rule_label(r) when is_map(r) do
    case get(r, "name") do
      n when is_binary(n) -> " (#{inspect(LogText.cap(n, 64))})"
      _ -> ""
    end
  end

  defp rule_label(_r), do: ""

  @doc false
  # One rule, from config or JSON: string or atom keys, enumerations as
  # strings or atoms (looked up, never created).
  @spec rule(term(), :config | :file) :: {:ok, Rule.t()} | {:error, String.t()}
  def rule(r, origin) when is_map(r) do
    with :ok <- known_keys(r, @rule_keys),
         {:ok, name} <- rule_name(get(r, "name")),
         {:ok, type} <- type(r),
         {:ok, window} <- window(get(r, "window_ms")),
         {:ok, missing} <- enum(get(r, "missing"), @missing, "healthy", "missing"),
         {:ok, severity} <- enum(get(r, "severity"), @severities, "error", "severity"),
         {:ok, senders} <- rule_senders(get(r, "senders")) do
      base = %Rule{
        name: name,
        type: type,
        window_ms: window,
        senders: senders,
        missing: String.to_existing_atom(missing),
        severity: String.to_existing_atom(severity)
      }

      typed(type, r, base, origin)
    end
  end

  def rule(_r, _origin), do: {:error, "must be a map"}

  defp type(r) do
    case Enum.filter(@types, &(get(r, &1) != nil)) do
      [type] -> {:ok, String.to_existing_atom(type)}
      [] -> {:error, "needs one of #{Enum.join(@types, ", ")}"}
      many -> {:error, "has more than one of #{Enum.join(many, ", ")}"}
    end
  end

  defp typed(:count, r, rule, _origin) do
    with {:ok, kinds} <- kinds(get(r, "count")),
         {:ok, source} <- optional_value(get(r, "source"), "source"),
         {:ok, subject} <- optional_value(get(r, "subject"), "subject"),
         {:ok, sev} <- min_severity(get(r, "min_severity")),
         {:ok, op, threshold} <- comparison(r, {:>=, 1}) do
      {:ok,
       %{
         rule
         | kinds: kinds,
           source: source,
           subject: subject,
           min_severity: sev,
           op: op,
           threshold: threshold
       }}
    end
  end

  defp typed(:vital, r, rule, _origin) do
    with {:ok, vital} <- vital_name(get(r, "vital"), "vital"),
         {:ok, subject} <- optional_value(get(r, "subject"), "subject"),
         {:ok, agg} <- enum(get(r, "agg"), @aggs, "last", "agg"),
         {:ok, op, threshold} <- comparison(r, nil) do
      {:ok,
       %{
         rule
         | vital: vital,
           subject: subject,
           agg: String.to_existing_atom(agg),
           op: op,
           threshold: threshold
       }}
    end
  end

  defp typed(:growth, r, rule, origin) do
    with :ok <- absent_key(r, "agg", "growth is always agg: delta"),
         {:ok, rule} <-
           typed(:vital, r |> drop("growth") |> Map.put("vital", get(r, "growth")), rule, origin) do
      {:ok, %{rule | type: :vital, agg: :delta}}
    end
  end

  defp typed(:error_rate, r, rule, _origin) do
    with {:ok, vitals} <- error_rate(get(r, "error_rate")),
         {:ok, op, threshold} <- comparison(r, nil),
         :ok <- ratio(threshold) do
      {:ok, %{rule | vital: vitals, op: op, threshold: threshold}}
    end
  end

  defp typed(:absent, r, rule, _origin) do
    with {:ok, vital} <- vital_name(get(r, "absent"), "absent"),
         {:ok, subject} <- optional_value(get(r, "subject"), "subject"),
         :ok <- no_comparison(r) do
      {:ok, %{rule | vital: vital, subject: subject}}
    end
  end

  defp typed(:adapter, _r, _rule, :file),
    do: {:error, "adapter rules are config only: a file can't name a module"}

  defp typed(:adapter, r, rule, :config) do
    mod = get(r, "adapter")
    args = get(r, "args") || %{}

    cond do
      not is_atom(mod) or not Code.ensure_loaded?(mod) ->
        {:error, "adapter must be a loaded module"}

      not function_exported?(mod, :evaluate, 2) ->
        {:error, "adapter #{inspect(mod)} must implement Healer.Healing.Contract.Adapter"}

      not is_map(args) ->
        {:error, "args must be a map"}

      true ->
        {:ok, %{rule | adapter: mod, args: args}}
    end
  end

  defp kinds(kinds) when is_list(kinds) and kinds != [] and length(kinds) <= 7 do
    known = Enum.map(HealCore.Signal.kinds(), &Atom.to_string/1)
    strings = Enum.map(kinds, &enum_string/1)

    case Enum.find(strings, &(&1 not in known)) do
      nil -> {:ok, Enum.uniq(strings)}
      bad -> {:error, "count: unknown signal kind #{inspect(bad)} (#{Enum.join(known, ", ")})"}
    end
  end

  defp kinds(_), do: {:error, "count must be a non-empty list of signal kinds"}

  defp min_severity(nil), do: {:ok, nil}

  defp min_severity(s) do
    known = Enum.map(HealCore.Signal.severities(), &Atom.to_string/1)
    s = enum_string(s)

    if s in known,
      do: {:ok, String.to_existing_atom(s)},
      else: {:error, "severity must be one of #{Enum.join(known, ", ")}"}
  end

  defp error_rate(name) when is_binary(name) or is_atom(name), do: vital_name(name, "error_rate")

  defp error_rate(%{} = m) do
    with :ok <- known_keys(m, ~w(errors total)),
         {:ok, errors} <- vital_name(get(m, "errors"), "error_rate.errors"),
         {:ok, total} <- vital_name(get(m, "total"), "error_rate.total") do
      {:ok, {errors, total}}
    end
  end

  defp error_rate(_), do: {:error, "error_rate must be a vital name or %{errors:, total:}"}

  defp ratio(t) when t >= 0 and t <= 1, do: :ok
  defp ratio(_), do: {:error, "an error rate is compared with a fraction from 0 to 1"}

  defp comparison(r, default) do
    case Enum.filter(@comparisons, fn {k, _op} -> get(r, Atom.to_string(k)) != nil end) do
      [{k, op}] ->
        case get(r, Atom.to_string(k)) do
          n when is_number(n) and abs(n) <= 1.0e15 -> {:ok, op, n}
          _ -> {:error, "#{k} must be a number"}
        end

      [] when default != nil ->
        {op, n} = default
        {:ok, op, n}

      [] ->
        {:error, "needs one of above, at_least, below, at_most"}

      _ ->
        {:error, "has more than one of above, at_least, below, at_most"}
    end
  end

  defp no_comparison(r) do
    if Enum.any?(@comparisons, fn {k, _} -> get(r, Atom.to_string(k)) != nil end),
      do: {:error, "absent takes no comparison: no reading in the window is the failure"},
      else: :ok
  end

  defp absent_key(r, key, why), do: if(get(r, key) == nil, do: :ok, else: {:error, why})

  defp window(nil), do: {:ok, nil}

  defp window(ms) when is_integer(ms) and ms >= @min_window and ms <= @max_window, do: {:ok, ms}

  defp window(ms),
    do:
      {:error,
       "window_ms must be an integer from #{@min_window} to #{@max_window}, got #{inspect(ms)}"}

  defp rule_name(n) when is_binary(n) do
    if byte_size(n) in 1..@name_bytes and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.\-]*\z/, n),
      do: {:ok, n},
      else: {:error, "name must be letters, digits, _ . - (at most #{@name_bytes} bytes)"}
  end

  defp rule_name(_), do: {:error, "needs a name"}

  defp vital_name(n, key) when is_atom(n) and not is_nil(n) and not is_boolean(n),
    do: vital_name(Atom.to_string(n), key)

  defp vital_name(n, key) when is_binary(n) do
    cond do
      not name_like?(n, @value_bytes) ->
        {:error, "#{key} must be a vital name of at most #{@value_bytes} bytes"}

      String.starts_with?(n, "contract/") ->
        {:error, "#{key}: contract/ names are the healer's own breach signals"}

      true ->
        {:ok, n}
    end
  end

  defp vital_name(_n, key), do: {:error, "#{key} must be a vital name"}

  # `senders:` as runbooks take them: :patient, :probe, :ingest (atoms or
  # strings), or an exact principal "<kind>:<id>". Never an atom created.
  defp rule_senders(nil), do: {:ok, nil}

  defp rule_senders(list)
       when is_list(list) and list != [] and length(list) <= @max_rule_senders do
    list
    |> Enum.reduce_while({:ok, []}, fn who, {:ok, acc} ->
      case rule_sender(who) do
        {:ok, who} -> {:cont, {:ok, [who | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, senders} -> {:ok, senders |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp rule_senders(_list),
    do: {:error, "senders must be a non-empty list of at most #{@max_rule_senders} principals"}

  defp rule_sender(who) when is_atom(who) and not is_nil(who) and not is_boolean(who),
    do: rule_sender(Atom.to_string(who))

  defp rule_sender(who) when who in @principal_kinds, do: {:ok, String.to_existing_atom(who)}

  defp rule_sender(who) when is_binary(who) do
    with true <- name_like?(who, @value_bytes),
         [kind, id] when kind in @principal_kinds and id != "" <- String.split(who, ":", parts: 2) do
      {:ok, who}
    else
      _ ->
        {:error,
         "senders: #{inspect(LogText.cap(who, 64))} is not patient, probe, ingest or <kind>:<id>"}
    end
  end

  defp rule_sender(_who), do: {:error, "senders must name principals"}

  defp optional_value(nil, _key), do: {:ok, nil}

  defp optional_value(v, key) when is_binary(v) do
    if name_like?(v, @value_bytes),
      do: {:ok, v},
      else: {:error, "#{key} must be at most #{@value_bytes} bytes"}
  end

  defp optional_value(_v, key), do: {:error, "#{key} must be a string"}

  defp name_like?(s, max),
    do: String.valid?(s) and byte_size(s) in 1..max and not String.contains?(s, <<0>>)

  defp enum(nil, _allowed, default, _key), do: {:ok, default}

  defp enum(v, allowed, _default, key) do
    s = enum_string(v)

    if s in allowed,
      do: {:ok, s},
      else: {:error, "#{key} must be one of #{Enum.join(allowed, ", ")}, got #{inspect(v)}"}
  end

  defp enum_string(v) when is_atom(v), do: Atom.to_string(v)
  defp enum_string(v) when is_binary(v), do: v
  defp enum_string(_v), do: ""

  defp bool(nil, default, _key), do: {:ok, default}
  defp bool(b, _default, _key) when is_boolean(b), do: {:ok, b}
  defp bool(_b, _default, key), do: {:error, "#{key} must be true or false"}

  # Config maps may use atom or string keys; a JSON file uses strings.
  defp get(m, key) do
    case Map.fetch(m, key) do
      {:ok, v} -> v
      :error -> atom_key(m, key)
    end
  end

  defp atom_key(m, key) do
    case Enum.find(m, fn {k, _v} -> is_atom(k) and key_string(k) == key end) do
      {_k, v} -> v
      nil -> nil
    end
  end

  defp drop(m, key), do: Map.reject(m, fn {k, _v} -> key_string(k) == key end)

  defp known_keys(m, allowed) do
    case Enum.find(Map.keys(m), &(key_string(&1) not in allowed)) do
      nil -> :ok
      bad -> {:error, "unknown key #{inspect(bad)}"}
    end
  end

  defp key_string(k) when is_atom(k), do: Atom.to_string(k)
  defp key_string(k) when is_binary(k), do: k
  defp key_string(_k), do: nil
end
