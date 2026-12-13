defmodule Healer.Triage do
  @moduledoc """
  Routes each signal to the open incident with the same patient and
  fingerprint, starting one if needed. The fingerprint is always recomputed
  here; a probe's own fingerprint is never trusted.

  Every signal, from a probe or from HTTP ingest, comes through here, so this
  is where it is made safe to store (`normalize/1`): an id or patient that
  doesn't fit its column or holds a NUL byte is rejected, and so is a kind or
  severity that isn't one of the protocol's, or a time (`at`) that isn't a
  date-time on or after the Unix epoch (1970); the time is kept as UTC
  microseconds. So an incident's opening insert never fails on what a
  sender chose. Source and subject are cut to #{255} bytes; NUL bytes and
  invalid UTF-8 in any string become U+FFFD; data strings are capped.

  A signal's data is bounded too, whoever sent it: at most `data_max_entries`
  entries in any one map or list (default 65, so a histogram with the most
  bounds a vital or OTLP metric may have, 64, keeps all its 65 buckets),
  `data_max_elements` values in all (default 512) and `data_max_bytes` of JSON (default 16 KiB), with
  strings cut to 4096 bytes and nesting past 8 levels replaced by nil. The
  walk goes through a map's keys in sorted order and a list's items in order,
  so the same data always keeps the same part. Anything dropped is counted
  under the reserved top-level key `"_truncated"` (`entries`, `elements`,
  `bytes`, and the `limits` applied); a `"_truncated"` key a sender put there
  is removed. The fingerprint never reads data, so a cut can't split an
  incident.

  A patient has at most `max_open_per_patient` incidents open at a time from
  each principal (config `:triage`, default 100; principals below). Past that,
  that principal's new fingerprints for the patient go to one overflow
  incident of its own for the patient (source `heals.overflow`, which no
  runbook matches), so a flood of distinct signals can't start unbounded
  processes. The signals keep their own kind, so health still sees them. The
  cap is per principal so that one sender (say, an ingest token allowed to
  report for the patient) can't use up the patient's room and push the
  patient's own probe signals into an overflow that no runbook treats.

  All patients together have at most `max_open_total` incidents open (default
  5000), so made-up patient names can't start unbounded processes either. Past
  that, signals go to one global overflow incident (patient `heals.overflow`);
  each signal is still stored under its own patient. Opening an incident is
  serialised (count, decide, start under one lock), so concurrent senders
  can't overrun either cap.

  Each incident also counts against the principal whose signal opened it: an
  HTTP ingest token (`ingest:<id>`, `Healer.Ingest.Access`), tokenless loopback ingest
  (`ingest:loopback`), a multi-patient probe's certificate (`probe:<id>`),
  a single-patient probe's certificate (`patient:<name>`), or a plaintext
  loopback probe (`loopback:<name>`). A principal has at most `max_open_per_principal`
  incidents open (default 500); past that its new fingerprints go to an
  overflow incident of its own (patient `heals.overflow`). So one sender that
  may report for many patients can't fill the global cap and stop new
  incidents, and treatments, for everyone else: it takes ten principals at
  their cap to reach the global one, which stays as the last resort.

  A principal's cap is shared fairly between its patients: at the cap, a
  patient that holds fewer of its open incidents than the cap divided by the
  number of its patients holding open incidents still opens one (up to twice
  the cap in all, and within `max_open_total`), so the patients holding the
  most overflow first and a few of them can't push the sender's other
  patients into its overflow.

  Sources `contract/<rule>` are the healer's own breach signals: from any
  other principal such a signal is rejected (`:reserved_source`). So is the
  source `heals/smoke`, the `heals doctor --smoke` signal, from anyone but
  the healer's own smoke principal (`Healer.Healing.Smoke`).

  The healer's own contract breaches (`Healer.Healing.Health.contract_sender/0`)
  are not one untrusted sender: they are exempt from `max_open_per_principal`
  and count per patient only (`max_open_per_patient`; a contract has at
  most 32 rules), so one patient's breaches never push another's into an
  overflow.

  The fingerprint is 64 bits (`HealCore.Signal.fingerprint/1`, part of the
  protocol), so a sender could search for a signal of another problem with
  the same one. An incident therefore takes only signals of its own problem
  (kind, source and subject): a signal that shares the fingerprint of an open
  incident of another problem goes to an incident keyed by 128 bits of the
  same digest instead (`HealCore.Signal.digest/1`), never into the other.

  What triage keeps (the patient as an incident key, the stored strings) is
  copied out of the message it was decoded from (`Healer.Copy`), so a long
  lived incident never keeps a request body alive. The warnings it writes
  per signal are rate limited per principal (`log_lines_per_second`,
  `log_lines_burst`, config `:triage`), and say how many were dropped.
  """

  alias HealCore.Signal
  alias Healer.Copy
  alias Healer.FairShare
  alias Healer.Healing.{Health, Smoke}
  alias Healer.Incident.Case
  alias Healer.Ingest.Throttle
  alias Healer.LogText

  @attempts 3

  @doc """
  Starts the process of every open incident that has none, as after a
  restart, so each closes after a quiet period even if no signal comes
  (`Healer.Incident.Case` resumes it and arms its timer), and counts again
  under its opener's caps. Run on startup after `Healer.Incidents.close_stale/1`.
  Returns how many it started.
  """
  @spec resume_open() :: non_neg_integer()
  def resume_open do
    Healer.Incidents.list_open()
    |> Enum.count(fn i ->
      key = {i.patient, i.fingerprint}

      Registry.lookup(Healer.IncidentRegistry, key) == [] and
        match?(
          {:ok, _},
          DynamicSupervisor.start_child(Healer.IncidentSupervisor, {Case, {key, nil, i.opener}})
        )
    end)
  end

  @doc """
  Records a signal against its incident. Returns the incident id.

  If the incident's process is gone when the signal arrives (it crashed and
  is restarting, or it just closed), the registry can still point at it for
  a moment. Triage then looks again and retries, up to #{@attempts} times.
  """
  @spec ingest(Signal.t(), String.t() | nil) :: {:ok, Ecto.UUID.t()} | {:error, term()}
  def ingest(%Signal{} = signal, principal \\ nil) do
    with {:ok, signal} <- normalize(signal),
         principal = principal || "patient:" <> signal.patient,
         :ok <- reserved(signal, principal) do
      key = {signal.patient, Signal.fingerprint(signal)}

      case ingest(key, signal, principal, @attempts) do
        {:error, :fingerprint_collision} ->
          wide = {signal.patient, binary_part(Signal.digest(signal), 0, 32)}
          ingest(wide, signal, principal, @attempts)

        other ->
          other
      end
    end
  end

  # The healer's own breach signals (Healer.Healing.Contract.Watch) have
  # source contract/<rule>: no probe or ingest token may send one, so none
  # shares (or stalls) a breach incident.
  defp reserved(%Signal{source: "contract/" <> _}, principal) do
    if principal == Health.contract_sender(),
      do: :ok,
      else: {:error, {:invalid_signal, :reserved_source}}
  end

  defp reserved(%Signal{source: "heals/smoke"}, principal) do
    if principal == Smoke.sender(),
      do: :ok,
      else: {:error, {:invalid_signal, :reserved_source}}
  end

  defp reserved(_signal, _principal), do: :ok

  @overflow "heals-overflow"
  @global_overflow_patient "heals.overflow"
  @default_max_open 100
  @default_max_total 5_000
  @default_max_principal 500

  # The incident a new fingerprint opens: its own, the patient's overflow, or
  # the global overflow. Called with the open lock held (and before it,
  # by overflowing/3, to find an overflow incident open already).
  defp route({patient, _fp} = key, signal, principal) do
    cfg = Application.fetch_env!(:healer, :triage)
    max = cfg[:max_open_per_patient] || @default_max_open
    total = cfg[:max_open_total] || @default_max_total
    per_principal = cfg[:max_open_per_principal] || @default_max_principal
    open_total = Registry.count(Healer.IncidentRegistry)
    overflowed = %{signal | source: "heals.overflow", subject: nil}

    cond do
      principal != Health.contract_sender() and
          over_principal_cap?(patient, principal, per_principal) ->
        warn(principal, fn ->
          "triage: #{LogText.quoted(principal)} has #{per_principal} open incidents; signal goes to its overflow"
        end)

        {{@global_overflow_patient, principal_overflow(principal)}, overflowed}

      open_total >= total ->
        warn(:global, fn ->
          "triage: #{total} incidents open; signal goes to the global overflow"
        end)

        {{@global_overflow_patient, @overflow}, overflowed}

      open_count(patient, principal) < max ->
        {key, signal}

      true ->
        warn(principal, fn ->
          "triage: #{LogText.quoted(patient)} has #{max} open incidents from #{LogText.quoted(principal)}; signal goes to its overflow"
        end)

        {{patient, principal_overflow(principal)}, overflowed}
    end
  end

  @doc """
  A warning about a principal's signals (or `:global`), within its log
  budget (`log_lines_per_second`, `log_lines_burst`, config `:triage`).
  """
  @spec warn(term(), (-> String.t())) :: boolean()
  def warn(principal, text) do
    cfg = Application.fetch_env!(:healer, :triage)

    Throttle.warn(
      {:triage_log, principal},
      text,
      Keyword.get(cfg, :log_lines_per_second, 1),
      Keyword.get(cfg, :log_lines_burst, 10)
    )
  end

  # The fair-share rule (Healer.FairShare), applied to a principal's open
  # incidents with its patients as the sub-parties: at max_open_per_principal,
  # a patient still opens a new incident while it holds less than the cap
  # divided by the number of that principal's patients holding open
  # incidents. So the patients with the most incidents overflow first, and a
  # few patients can't push every other patient behind the same sender into
  # an overflow no runbook treats. Twice the cap bounds what all of them hold,
  # with max_open_total and max_open_per_patient as always.
  defp over_principal_cap?(patient, principal, per_principal) do
    principal_count(principal) >= per_principal and
      not FairShare.admit?(held_by_patient(principal), per_principal, patient)
  end

  # The principal's open incidents per patient; its own overflow incident is
  # no patient's share.
  defp held_by_patient(principal) do
    Healer.IncidentRegistry
    |> Registry.select([{{{:"$1", :_}, :_, :"$2"}, [{:==, :"$2", principal}], [:"$1"]}])
    |> Enum.frequencies()
    |> Map.delete(@global_overflow_patient)
  end

  defp principal_count(principal) do
    Registry.count_select(Healer.IncidentRegistry, [
      {{:_, :_, :"$1"}, [{:==, :"$1", principal}], [true]}
    ])
  end

  # One overflow incident per principal (globally, and per patient); the fingerprint names it by hash, so
  # it fits its column whatever the principal.
  defp principal_overflow(principal),
    do: @overflow <> "-" <> Base.encode16(:crypto.hash(:sha256, principal), case: :lower)

  # The patient's incidents opened by this principal; the registry value is
  # the principal that opened each one.
  defp open_count(patient, principal) do
    Registry.count_select(Healer.IncidentRegistry, [
      {{{:"$1", :_}, :_, :"$2"}, [{:andalso, {:==, :"$1", patient}, {:==, :"$2", principal}}],
       [true]}
    ])
  end

  @column 255
  @data_string 4_096
  @data_depth 8
  @data_entries 65
  @data_elements 512
  @data_bytes 16_384

  @doc "The signal made safe to store, or why it can't be."
  @spec normalize(Signal.t()) :: {:ok, Signal.t()} | {:error, {:invalid_signal, atom()}}
  def normalize(%Signal{} = s) do
    at = time(s.at)

    cond do
      not key?(s.id) ->
        {:error, {:invalid_signal, :id}}

      not key?(to_string(s.patient)) ->
        {:error, {:invalid_signal, :patient}}

      s.kind not in Signal.kinds() ->
        {:error, {:invalid_signal, :kind}}

      s.severity not in Signal.severities() ->
        {:error, {:invalid_signal, :severity}}

      at == nil ->
        {:error, {:invalid_signal, :at}}

      true ->
        # Copied: the patient becomes an incident key, and every string here
        # may be a slice of a request body or probe message.
        {:ok,
         Copy.deep(%{
           s
           | id: s.id,
             patient: to_string(s.patient),
             at: at,
             source: field(s.source),
             subject: s.subject && field(s.subject),
             data: data(s.data)
         })}
    end
  end

  # The time as UTC microseconds, or nil when no clock could have meant it:
  # not a DateTime, or before the Unix epoch. Checked here, before any lock,
  # with the kind and severity: every column an incident's opening insert
  # writes is storable once normalize/1 has passed, so an open under the
  # shared open lock never fails on what the sender chose. (Later times are
  # clamped to the arrival, Healer.Incident.Case.occurred_at/2.)
  defp time(%DateTime{} = at) do
    case DateTime.from_unix(DateTime.to_unix(at, :microsecond), :microsecond) do
      {:ok, utc} when utc.year >= 1970 -> utc
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp time(_at), do: nil

  # Ids and patients are keys: changing them would merge or misroute, so a bad
  # one is refused, not repaired.
  @doc "Whether `v` may be a key (an id, a patient): at most #{@column} bytes of UTF-8, no NUL."
  @spec key?(term()) :: boolean()
  def key?(v),
    do:
      is_binary(v) and v != "" and byte_size(v) <= @column and String.valid?(v) and
        not String.contains?(v, <<0>>)

  @doc """
  A free-text column (source, subject) made safe to store: invalid UTF-8 and
  NUL replaced, cut to #{@column} bytes without splitting a character.

  The work is bounded by the column, not the input: only a prefix is looked
  at, since nothing past it can reach the result (cleaning only grows a
  string, and a character that crosses the prefix end crosses the column).
  """
  @spec field(term()) :: String.t()
  def field(v), do: v |> to_string() |> LogText.cap(@column)

  # data/1: the signal's data made safe to store. Strings are cleaned and cut,
  # nesting past @data_depth becomes nil, and the whole map is bounded: at most
  # max_entries entries in any one map or list, max_elements values in all, and
  # max_bytes of JSON. The walk is in a fixed order (a map's keys sorted, a
  # list's items in order), so the same data always keeps the same part. What
  # was dropped is counted under "_truncated", a key reserved for this.
  @truncated "_truncated"
  @marker_reserve 160

  defp data(v) do
    cfg = Application.get_env(:healer, :triage, [])

    bound(v, %{
      entries: cfg[:data_max_entries] || @data_entries,
      elements: cfg[:data_max_elements] || @data_elements,
      bytes: cfg[:data_max_bytes] || @data_bytes
    })
  end

  @doc """
  A map from a peer made safe to store, as a signal's data is: strings
  cleaned and cut to `limits.string` bytes (default #{@data_string}),
  nesting past #{@data_depth} levels nil, at most `limits.entries` entries
  in any one map or list, `limits.elements` values in all and
  `limits.bytes` of JSON, walked in a fixed order; what was dropped is
  counted under `"_truncated"`. Anything but a map is `%{}`.
  """
  @spec bound(term(), %{
          required(:entries) => pos_integer(),
          required(:elements) => pos_integer(),
          required(:bytes) => pos_integer(),
          optional(:string) => pos_integer()
        }) :: map()
  def bound(v, _limits) when not is_map(v) or is_struct(v), do: %{}

  def bound(v, limits) do
    limits = Map.put_new(limits, :string, @data_string)

    budget = %{elements: limits.elements, bytes: max(limits.bytes - @marker_reserve, 2)}
    dropped = %{"entries" => 0, "elements" => 0, "bytes" => 0}

    {kept, _budget, dropped} =
      container(Map.delete(v, @truncated), 0, limits, budget, dropped)

    if Enum.all?(dropped, fn {_, n} -> n == 0 end),
      do: kept,
      else:
        Map.put(
          kept,
          @truncated,
          Map.put(
            dropped,
            "limits",
            limits |> Map.delete(:string) |> Map.new(fn {k, n} -> {Atom.to_string(k), n} end)
          )
        )
  end

  # A map or list: its first `entries` items, each kept while the element and
  # byte budgets last. The budget already holds the container's own brackets.
  defp container(v, depth, limits, budget, dropped) do
    {items, kind} =
      if is_list(v),
        do: {v, :list},
        else: {v |> Map.to_list() |> Enum.sort_by(&elem(&1, 0)), :map}

    {taken, over} = split(items, limits.entries)
    dropped = bump(dropped, "entries", over)
    budget = %{budget | bytes: budget.bytes - 2}

    {acc, budget, dropped} =
      Enum.reduce(taken, {[], budget, dropped}, fn item, {acc, budget, dropped} ->
        case item(kind, item, depth, limits, budget, dropped) do
          {:ok, kept, budget, dropped} -> {[kept | acc], budget, dropped}
          {:drop, reason} -> {acc, budget, bump(dropped, reason, 1)}
        end
      end)

    acc = Enum.reverse(acc)
    {if(kind == :map, do: Map.new(acc), else: acc), budget, dropped}
  end

  # One map entry or list item, charged one element and its encoded size: a
  # separator, and for an entry its key and colon.
  defp item(_kind, _item, _depth, _limits, %{elements: n}, _dropped) when n <= 0,
    do: {:drop, "elements"}

  defp item(:list, v, depth, limits, budget, dropped),
    do: charge(:item, v, 1, depth, limits, budget, dropped)

  defp item(:map, {k, v}, depth, limits, budget, dropped) do
    key = data_key(k)

    case key_size(key) do
      nil -> {:drop, "bytes"}
      size -> charge({:key, key}, v, size + 2, depth, limits, budget, dropped)
    end
  end

  defp charge(slot, v, overhead, depth, limits, budget, dropped) do
    budget = %{budget | elements: budget.elements - 1, bytes: budget.bytes - overhead}

    case value(v, depth + 1, limits, budget, dropped) do
      {:ok, kept, budget, dropped} ->
        {:ok, slotted(slot, kept), budget, dropped}

      :too_big ->
        {:drop, "bytes"}
    end
  end

  defp slotted(:item, v), do: v
  defp slotted({:key, k}, v), do: {k, v}

  defp value(_v, depth, _limits, budget, dropped) when depth > @data_depth,
    do: fit(nil, budget, dropped)

  defp value(v, depth, limits, budget, dropped)
       when is_list(v) or (is_map(v) and not is_struct(v)) do
    if budget.bytes < 2 do
      :too_big
    else
      {kept, budget, dropped} = container(v, depth, limits, budget, dropped)
      {:ok, kept, budget, dropped}
    end
  end

  defp value(v, _depth, limits, budget, dropped) when is_binary(v),
    do: v |> LogText.cap(limits.string) |> fit(budget, dropped)

  defp value(v, _depth, _limits, budget, dropped), do: fit(v, budget, dropped)

  defp fit(v, budget, dropped) do
    case json_size(v) do
      n when is_integer(n) and n <= budget.bytes ->
        {:ok, v, %{budget | bytes: budget.bytes - n}, dropped}

      _ ->
        :too_big
    end
  end

  # The encoded size of a scalar or key; nil for what JSON can't hold.
  defp json_size(v) do
    case Jason.encode(v) do
      {:ok, json} -> byte_size(json)
      {:error, _} -> nil
    end
  end

  defp split(items, n) do
    {taken, rest} = Enum.split(items, n)
    {taken, length(rest)}
  end

  defp bump(dropped, _reason, 0), do: dropped
  defp bump(dropped, reason, n), do: Map.update!(dropped, reason, &(&1 + n))

  defp data_key(k) when is_binary(k), do: LogText.cap(k, @column)
  defp data_key(k), do: k

  # A key's encoded size; JSON writes atom and number keys as strings.
  defp key_size(k) when is_binary(k), do: json_size(k)
  defp key_size(k) when is_atom(k) or is_number(k), do: json_size(to_string(k))
  defp key_size(_k), do: nil

  defp ingest(_key, _signal, _principal, 0), do: {:error, :incident_unavailable}

  defp ingest(key, signal, principal, attempts) do
    with {:ok, pid} <- incident_for(key, signal, principal) do
      try do
        Case.record(pid, signal, principal)
      catch
        :exit, {reason, _} = exit ->
          if gone?(reason) do
            Process.sleep(5)
            ingest(key, signal, principal, attempts - 1)
          else
            exit(exit)
          end
      end
    end
  end

  # The process ended between the registry lookup and the call.
  defp gone?(reason) when reason in [:noproc, :normal, :shutdown], do: true
  defp gone?({:shutdown, _}), do: true
  defp gone?(_), do: false

  defp incident_for(key, signal, principal) do
    case Registry.lookup(Healer.IncidentRegistry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        with :none <- overflowing(key, signal, principal), do: locked_open(key, signal, principal)
    end
  end

  # Count, decide and start under one lock, so concurrent senders can't
  # each see room under a cap and all start an incident.
  defp locked_open(key, signal, principal) do
    :global.trans(
      {{__MODULE__, :open}, self()},
      fn -> open(route(key, signal, principal), principal) end,
      [node()]
    )
  end

  # A sender past a cap whose overflow incident is open already goes there
  # without the open lock: a capped sender's flood of new fingerprints
  # never queues for the one lock every other sender needs. Outside the
  # lock the counts may be a moment old: at worst a signal goes to the
  # overflow just as room opens up, never past a cap (nothing is started
  # here).
  defp overflowing(key, signal, principal) do
    case route(key, signal, principal) do
      {^key, _signal} ->
        :none

      {overflow, _signal} ->
        case Registry.lookup(Healer.IncidentRegistry, overflow) do
          [{pid, _}] -> {:ok, pid}
          [] -> :none
        end
    end
  end

  defp open({key, opener}, principal) do
    case Registry.lookup(Healer.IncidentRegistry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(
               Healer.IncidentSupervisor,
               {Case, {key, opener, principal}}
             ) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end
    end
  end
end
