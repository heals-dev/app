defmodule HealProbe.Executor do
  @moduledoc """
  Runs signed treatment steps from the healer, after the admission checks
  (`HealProtocol.Admission`, in their fixed order):

  bad signature → another patient → expired → another session or a replayed
  nonce → remedy not
  registered here → local kill switch on → over the local rate limit →
  the remedy's own validation.

  Only then does the step run: `ACTION_APPLY` runs the remedy and keeps its
  undo data here, behind an opaque `undo_ref`; `ACTION_ROLLBACK` takes an
  `undo_ref` and undoes that step. Steps run one at a time. An undo is used
  up when its rollback starts, whatever the outcome: a rollback that failed
  or overran can't be run a second time.

  A remedy's `validate/1` runs like the remedy, in its own process within
  the same deadline: one that hangs or raises refuses only that step
  (`invalid_params`).

  A remedy (or rollback) still running at its deadline is stopped, and its
  step is not answered (`handle/3` returns `:unknown`): what it changed
  before it was stopped is unknown. So is a remedy that fails after it
  changed something and returns `{:error, {:partial, reason}}` (a restart
  that stopped a child but couldn't start it again), and one that raises,
  exits (a call of its own that timed out) or dies once it is being applied:
  only an `{:error, reason}` it returns itself is answered as failed. A failure would tell the healer that
  nothing changed, and it would record the treatment as rolled back while
  the change may be in place. Without an answer the healer times the step
  out and ends the treatment interrupted, freezing the patient until a
  person looks.

  A step refused without its signature being checked (past the
  bad-signature cutoff, or by the link past its limit in flight) can't spend
  its nonce, so its envelope is remembered for the session instead: sent
  again, it is refused as a replay, and a step the healer was told didn't run
  never runs later. At most 1000 are remembered for a session; past that
  every step of the session is refused.

  Undo data is bounded: at most 1000 entries (`:max_undo`), each kept for
  at most 24 hours (`:undo_ttl_ms`). Past either bound the oldest is
  forgotten, and a rollback of a forgotten `undo_ref` is refused as
  `invalid_params`, like any unknown one.

  The healer's public keys are pinned in the probe's config
  (`healer_keys: ["path/to/healer.pub.json"]`, see `HealProtocol.Keys`).
  Without pinned keys every treatment is refused as `bad_signature`.

  Params arrive as JSON (string keys and values); each remedy's `validate/1`
  turns them into what it needs and never creates atoms.
  """
  use GenServer

  require Logger

  alias HealProtocol.{Admission, Convert, Envelope, Keys}
  alias Heals.V1.{SignedEnvelope, TreatmentResult, TreatmentStep}

  @default_rate 6
  @window_ms 60_000
  # Bad signatures a minute: past it, steps are refused (rate_limited)
  # without a signature check until the minute has passed, so a flood of
  # forged envelopes costs no verifying. The same bound as the SDKs.
  @max_bad_signatures 10
  @max_refused 1_000
  @run_timeout 10_000
  @skew_seconds 30
  @max_undo 1_000
  @undo_ttl_ms 24 * 60 * 60 * 1_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Admits and runs one signed step that arrived on the link's session
  `session_id` (`Welcome.session_id`). A step issued for any other session is
  refused as a replay. Answers with a `TreatmentResult`, or `:unknown` for a
  step that overran its deadline, which is not to be answered.

  `live?` says whether that session still is. Steps wait in the executor's
  mailbox while another runs; one still waiting when its session ends is
  refused as a replay, without running, since its result and undo_ref could
  no longer reach the healer.
  """
  @spec handle(SignedEnvelope.t(), String.t() | nil, (-> boolean())) ::
          TreatmentResult.t() | :unknown
  def handle(%SignedEnvelope{} = envelope, session_id, live? \\ fn -> true end),
    do: GenServer.call(__MODULE__, {:handle, envelope, session_id, live?}, @run_timeout + 1_000)

  @doc """
  Turns the local kill switch on or off. With it on, no treatment runs.

  It never waits for a running step: the switch is an atomic the executor
  reads at admission and again right before the remedy (or rollback) runs.

  The switch belongs to the VM, not to the executor process: it holds across
  executor and probe restarts, and it can be set before the probe starts. A
  restart never turns it off; only `kill_switch(false)` does.
  """
  @spec kill_switch(boolean()) :: :ok
  def kill_switch(on?) when is_boolean(on?) do
    :atomics.put(switch(), 1, if(on?, do: 1, else: 0))
    :ok
  end

  # The one switch of this VM, made on first use. Making it is serialised, so
  # a switch turned on while the executor starts is never replaced by a new one.
  defp switch do
    case :persistent_term.get({__MODULE__, :kill_switch}, nil) do
      nil ->
        :global.trans({{__MODULE__, :kill_switch}, self()}, &make_switch/0, [node()])

      ref ->
        ref
    end
  end

  defp make_switch do
    case :persistent_term.get({__MODULE__, :kill_switch}, nil) do
      nil ->
        ref = :atomics.new(1, [])
        :persistent_term.put({__MODULE__, :kill_switch}, ref)
        ref

      ref ->
        ref
    end
  end

  @impl true
  def init(opts) do
    case keys(Keyword.get(opts, :healer_keys, [])) do
      {:ok, keys} ->
        # Kept from before a restart: the start option can turn it on, never off.
        switch = switch()
        if Keyword.get(opts, :kill_switch, false), do: :atomics.put(switch, 1, 1)

        {:ok,
         %{
           patient: Keyword.fetch!(opts, :patient),
           keys: keys,
           kill_switch: switch,
           max_per_minute: Keyword.get(opts, :max_treatments_per_minute, @default_rate),
           run_timeout: Keyword.get(opts, :run_timeout_ms, @run_timeout),
           nonces: %{},
           # Steps issued before the nonce store started are refused, so a
           # restart (which empties it) can't readmit a step that already ran.
           started_at: Keyword.get(opts, :started_at, DateTime.utc_now()),
           # ref => {token, kept_at (monotonic ms), seq}; bounded by count and age.
           undo: %{},
           max_undo: Keyword.get(opts, :max_undo, @max_undo),
           undo_ttl_ms: Keyword.get(opts, :undo_ttl_ms, @undo_ttl_ms),
           recent: [],
           bad_signatures: [],
           # {session_id, digests of envelopes refused unverified on it}.
           refused: {nil, MapSet.new()},
           refusal_logs: [],
           refusals_unlogged: 0
         }}

      {:error, reason} ->
        {:stop, {:healer_keys, reason}}
    end
  end

  @impl true
  def handle_call({:handle, envelope, session_id, live?}, {caller, _}, s) do
    # The caller gives up after its call timeout; a step it no longer waits
    # for can't report either.
    live? = fn -> Process.alive?(caller) and live?.() end

    if live?.(),
      do: admit_and_run(envelope, session_id, live?, s),
      else: {:reply, rejected(envelope, :replay), log_refusal(s, :replay)}
  end

  # Past the bad-signature cutoff a step is refused unverified, so its nonce
  # can't be spent: its envelope (its payload's digest) is remembered for
  # the session instead, and sent again it is a replay, so a step the healer
  # was told didn't run never runs later. At most @max_refused are kept for a
  # session; past that every step of the session is refused.
  defp admit_and_run(envelope, session_id, live?, s) do
    now = DateTime.utc_now()
    s = prune(s, now)
    refused = refused(s, session_id)
    digest = :crypto.hash(:sha256, envelope.payload || "")

    cond do
      MapSet.member?(refused, digest) ->
        {:reply, rejected(envelope, :replay), log_refusal(s, :replay)}

      MapSet.size(refused) >= @max_refused ->
        {:reply, rejected(envelope, :rate_limited), log_refusal(s, :rate_limited)}

      length(s.bad_signatures) >= @max_bad_signatures ->
        s = %{s | refused: {session_id, MapSet.put(refused, digest)}}
        {:reply, rejected(envelope, :rate_limited), log_refusal(s, :rate_limited)}

      true ->
        s = %{s | refused: {session_id, refused}}
        admit_and_run(envelope, session_id, live?, s, now)
    end
  end

  # The envelopes refused unverified on this session; a new session starts
  # with none (a step of another session is refused as a replay anyway).
  defp refused(%{refused: {session_id, refused}}, session_id), do: refused
  defp refused(_s, _session_id), do: MapSet.new()

  defp admit_and_run(envelope, session_id, live?, s, now) do
    case Admission.check(envelope, Map.put(context(s, now), :session_id, session_id)) do
      {:ok, step} ->
        s = %{spend(s, step) | recent: [now | s.recent]}

        # Checked again right before the remedy runs: validation may have
        # taken a while, and the switch may have been turned on meanwhile.
        cond do
          killed?(s) ->
            {:reply, rejected(envelope, :kill_switch), log_refusal(s, :kill_switch)}

          # So may the session have ended.
          not live?.() ->
            {:reply, rejected(envelope, :replay), log_refusal(s, :replay)}

          true ->
            run_admitted(envelope, step, live?, s)
        end

      {:reject, reason, step} ->
        # A step refused past the session check uses up its nonce too: sent
        # again later in the session, it is a replay, not a second chance.
        s = if step && Admission.spends_nonce?(reason), do: spend(s, step), else: s

        s =
          if reason == :bad_signature,
            do: %{s | bad_signatures: [now | s.bad_signatures]},
            else: s

        result = rejected(envelope, reason)
        {:reply, result, log_refusal(s, reason)}
    end
  end

  defp run_admitted(envelope, step, live?, s) do
    case run(step, s, live?) do
      {{:refused, reason}, s} ->
        {:reply, rejected(envelope, reason), log_refusal(s, reason)}

      {result, s} ->
        audit(step, result)
        {:reply, result, s}
    end
  end

  defp spend(s, step), do: %{s | nonces: Map.put(s.nonces, step.nonce, expiry(step))}

  defp context(s, now) do
    %{
      keys: s.keys,
      patient: s.patient,
      now: now,
      store_started_at: s.started_at,
      seen_nonce?: &Map.has_key?(s.nonces, &1),
      registered?: &registered?/1,
      kill_switch?: killed?(s),
      within_limits?: fn _step -> length(s.recent) < s.max_per_minute end,
      validate: &validate(&1, s)
    }
  end

  defp killed?(s), do: :atomics.get(s.kill_switch, 1) == 1

  defp registered?(name),
    do: Enum.any?(HealProbe.Remedies.list(), &(Atom.to_string(&1.name) == name))

  # A rollback names a step this probe applied; an apply must pass the
  # remedy's own validation.
  defp validate(%TreatmentStep{action: :ACTION_ROLLBACK, undo_ref: ref, remedy: remedy}, s) do
    case Map.fetch(s.undo, ref) do
      {:ok, {{name, _}, _at, _seq}} ->
        if(Atom.to_string(name) == remedy, do: :ok, else: {:error, :wrong_remedy})

      :error ->
        {:error, :unknown_undo_ref}
    end
  end

  defp validate(%TreatmentStep{action: :ACTION_APPLY} = step, s) do
    with {:ok, module} <- module(step.remedy),
         {{:ok, _}, _ms} <- timed(fn -> module.validate(params(step)) end, s.run_timeout),
         do: :ok,
         else: (_ -> {:error, :invalid_params})
  end

  defp validate(_step, _s), do: {:error, :unknown_action}

  defp run(%TreatmentStep{action: :ACTION_APPLY} = step, s, live?) do
    {name, _} = remedy_name(step.remedy)

    # Remedies.run validates the params once more; the switch and the session
    # are read again after that, right before the remedy is applied. The tag
    # tells this refusal from any error the remedy itself returns.
    tag = make_ref()
    # Set once the guard lets the remedy's apply/1 start: from then on a crash
    # may come after the change was made.
    passed = :atomics.new(1, [])

    guard = fn ->
      cond do
        killed?(s) -> {:error, {tag, :kill_switch}}
        not live?.() -> {:error, {tag, :replay}}
        true -> :atomics.put(passed, 1, 1)
      end
    end

    outcome = timed(fn -> HealProbe.Remedies.run(name, params(step), guard) end, s.run_timeout)

    case settle(outcome, :atomics.get(passed, 1) == 1) do
      {:deadline, _ms} ->
        {:unknown, s}

      {{:error, {:refused, {^tag, reason}}}, _ms} ->
        {{:refused, reason}, s}

      {{:ok, token}, ms} ->
        ref = 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

        {result(step, :OUTCOME_APPLIED, ms, undo_ref: ref), keep_undo(s, ref, token)}

      # It failed after it changed something: not "nothing changed".
      {{:error, {:partial, _reason}}, _ms} ->
        {:unknown, s}

      {{:error, reason}, ms} ->
        {result(step, :OUTCOME_FAILED, ms, detail: short(reason)), s}
    end
  end

  defp run(%TreatmentStep{action: :ACTION_ROLLBACK, undo_ref: ref} = step, s, _live?) do
    # Used up as the rollback starts, whatever its outcome.
    {{token, _at, _seq}, undo} = Map.pop!(s.undo, ref)
    s = %{s | undo: undo}

    case settle(timed(fn -> HealProbe.Remedies.rollback(token) end, s.run_timeout), false) do
      {:deadline, _ms} ->
        {:unknown, s}

      {:ok, ms} ->
        {result(step, :OUTCOME_ROLLED_BACK, ms, undo_ref: ref), s}

      {{:error, reason}, ms} ->
        {result(step, :OUTCOME_FAILED, ms, detail: short(reason)), s}
    end
  end

  # The oldest entries go first, so at most max_undo are ever kept.
  defp keep_undo(s, ref, token) do
    undo =
      if map_size(s.undo) >= s.max_undo do
        s.undo
        |> Enum.sort_by(fn {_ref, {_token, _at, seq}} -> seq end)
        |> Enum.drop(map_size(s.undo) - s.max_undo + 1)
        |> Map.new()
      else
        s.undo
      end

    entry = {token, System.monotonic_time(:millisecond), System.unique_integer([:monotonic])}
    %{s | undo: Map.put(undo, ref, entry)}
  end

  # The remedy runs in its own process with a deadline, so a stuck remedy
  # can't hold the executor forever. One stopped at the deadline is
  # `:deadline`, not an error: its outcome is unknown. That process is monitored, not linked:
  # a remedy that links a helper which crashes ends its own step, and never
  # takes the executor (with its nonces, undo tokens and rate limit) down.
  defp timed(fun, timeout) do
    started = System.monotonic_time(:millisecond)
    parent = self()
    tag = make_ref()
    callers = [parent | Process.get(:"$callers", [])]

    {pid, mon} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        send(parent, {tag, safe(fun)})
      end)

    outcome =
      receive do
        {^tag, value} ->
          Process.demonitor(mon, [:flush])
          value

        {:DOWN, ^mon, :process, ^pid, reason} ->
          {:crashed, {:down, reason}}
      after
        timeout ->
          Process.exit(pid, :kill)
          Process.demonitor(mon, [:flush])

          # It may have answered just before it was killed.
          receive do
            {^tag, value} -> value
          after
            0 -> :deadline
          end
      end

    {outcome, System.monotonic_time(:millisecond) - started}
  end

  # A remedy that raised, exited (a call of its own that timed out) or died
  # once it was being applied may have made its change: its outcome is
  # unknown, as at the deadline. Before that (or in a rollback) a crash is a
  # failure. Only an error the remedy returned is a failure once applying.
  defp settle({{:crashed, _reason}, ms}, true = _applying?), do: {:deadline, ms}
  defp settle({{:crashed, reason}, ms}, false), do: {{:error, reason}, ms}
  defp settle(outcome, _applying?), do: outcome

  # An exception is kept whole here; only its type ever leaves (short/1).
  # `:crashed`, not `:error`: what a remedy returns is told from a crash.
  defp safe(fun) do
    fun.()
  rescue
    e -> {:crashed, e}
  catch
    kind, reason -> {:crashed, {kind, reason}}
  end

  defp module(remedy) do
    case remedy_name(remedy) do
      {name, true} -> HealProbe.Remedies.module(name)
      _ -> {:error, :unknown_remedy}
    end
  end

  # Registered remedy names are atoms that already exist.
  defp remedy_name(remedy) do
    {String.to_existing_atom(remedy), true}
  rescue
    ArgumentError -> {nil, false}
  end

  defp params(step), do: HealProtocol.JSON.from_struct(step.params)

  defp result(step, outcome, ms, extra) do
    struct!(
      %TreatmentResult{
        treatment_id: step.treatment_id,
        step_index: step.step_index,
        outcome: outcome,
        duration_ms: ms
      },
      extra
    )
  end

  # At most @max_refusal_logs a minute, so a healer (or anyone on its link)
  # sending bad envelopes can't flood the patient's logs; the rest are counted.
  @max_refusal_logs 10
  defp log_refusal(s, reason) do
    now = System.monotonic_time(:millisecond)
    recent = Enum.filter(s.refusal_logs, &(now - &1 < 60_000))

    if length(recent) < @max_refusal_logs do
      more = if s.refusals_unlogged > 0, do: " (#{s.refusals_unlogged} more not logged)", else: ""
      Logger.warning("heal_probe: treatment refused: #{reason}#{more}")
      %{s | refusal_logs: [now | recent], refusals_unlogged: 0}
    else
      %{s | refusal_logs: recent, refusals_unlogged: s.refusals_unlogged + 1}
    end
  end

  @doc """
  The result for an envelope refused before admission, such as one over the
  link's limit of treatments in flight. Runs nothing.
  """
  @spec refuse(SignedEnvelope.t(), HealProtocol.Admission.reason()) :: TreatmentResult.t()
  def refuse(%SignedEnvelope{} = envelope, reason), do: rejected(envelope, reason)

  # A refused envelope may not even decode; answer with what can be read.
  # Its payload is unverified: one whose signature failed is never decoded,
  # and any other is decoded only past the wire check, so a peer without the
  # signing key can't make the decoder (here or in the link) do quadratic work.
  defp rejected(%SignedEnvelope{payload: payload}, reason) do
    step =
      with true <- reason != :bad_signature,
           {:ok, step} <- Envelope.decode_step(payload) do
        step
      else
        _ -> %TreatmentStep{}
      end

    %TreatmentResult{
      treatment_id: step.treatment_id,
      step_index: step.step_index,
      outcome: :OUTCOME_REJECTED,
      reject_reason: Admission.to_wire(reason)
    }
  end

  defp expiry(step) do
    case Convert.from_timestamp(step.expires_at) do
      {:ok, at} -> DateTime.add(at, @skew_seconds)
      _ -> DateTime.add(DateTime.utc_now(), 3600)
    end
  end

  # Forget nonces once their step can no longer be admitted anyway, and undo
  # data past its age.
  defp prune(s, now) do
    cutoff = DateTime.add(now, -@window_ms, :millisecond)
    kept_since = System.monotonic_time(:millisecond) - s.undo_ttl_ms

    %{
      s
      | nonces: Map.reject(s.nonces, fn {_, until} -> DateTime.compare(until, now) == :lt end),
        recent: Enum.filter(s.recent, &(DateTime.compare(&1, cutoff) == :gt)),
        bad_signatures: Enum.filter(s.bad_signatures, &(DateTime.compare(&1, cutoff) == :gt)),
        undo: Map.filter(s.undo, fn {_, {_, at, _}} -> at > kept_since end)
    }
  end

  defp audit(step, :unknown) do
    Logger.warning(
      "heal_probe: treatment #{HealProbe.Clean.quoted(step.treatment_id)} step #{step.step_index} " <>
        "#{step.action} #{HealProbe.Clean.quoted(step.remedy)}: overran its deadline, crashed or failed part way, " <>
        "outcome unknown; not answered, so the healer ends it interrupted"
    )
  end

  defp audit(step, result) do
    Logger.info(
      "heal_probe: treatment #{HealProbe.Clean.quoted(step.treatment_id)} step #{step.step_index} " <>
        "#{step.action} #{HealProbe.Clean.quoted(step.remedy)}: #{result.outcome}" <>
        if(result.detail != "", do: " (#{result.detail})", else: "")
    )
  end

  defp keys([]), do: {:ok, %{}}
  defp keys(%{} = pinned), do: {:ok, pinned}
  defp keys(paths) when is_list(paths), do: Keys.read_pinned(paths)

  # Only the reason's type goes to the healer and the log, as for crash
  # signals: an exception message or an error term can quote application data.
  defp short(reason), do: HealProbe.Clean.reason_type(reason)
end
