defmodule HealProbe.ExecutorTest do
  @moduledoc "Signed treatment steps: every admission check, apply, rollback and failure."
  use ExUnit.Case, async: false

  alias HealProbe.Executor
  alias HealProtocol.{Convert, Envelope, JSON}
  alias Heals.V1.{TreatmentResult, TreatmentStep}

  @moduletag :capture_log

  defmodule Tally do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :tally,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Adds to a counter."
      }

    # JSON numbers arrive as floats (protobuf Struct).
    def validate(%{"by" => by}) when is_number(by) and by > 0 and round(by) == by,
      do: {:ok, %{by: round(by)}}

    def validate(%{"boom" => true}), do: {:ok, :boom}
    def validate(%{"leak" => true}), do: {:ok, :leak}
    def validate(%{"link_crash" => true}), do: {:ok, :link_crash}
    def validate(%{"partial" => true}), do: {:ok, :partial}
    def validate(%{"late_call" => true}), do: {:ok, :late_call}
    def validate(_), do: {:error, :need_positive_by}

    # Counts, then raises: the change is in place.
    def apply(:boom) do
      Agent.update(__MODULE__, &(&1 + 1))
      raise("remedy blew up")
    end

    # Its change is made, then a call it waits on times out (an exit).
    def apply(:late_call) do
      Agent.update(__MODULE__, &(&1 + 1))
      GenServer.call(spawn(fn -> Process.sleep(:infinity) end), :never_answered, 10)
    end

    def apply(:partial), do: {:error, {:partial, :left_stopped}}
    def apply(:leak), do: {:error, {:db_down, "postgres://app:hunter2@db/prod"}}

    # A helper the remedy links crashes: only the remedy's own process goes.
    def apply(:link_crash) do
      spawn_link(fn -> exit({:helper_died, "hunter2"}) end)
      Process.sleep(:infinity)
    end

    def apply(%{by: by}), do: {:ok, Agent.get_and_update(__MODULE__, &{by, &1 + by})}
    def rollback(by), do: Agent.update(__MODULE__, &(&1 - by))
  end

  defmodule Stuck do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :stuck,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Can't be undone."
      }

    def validate(_), do: {:ok, %{}}
    def apply(_), do: {:ok, :token}
    def rollback(_), do: {:error, :stuck}
  end

  defmodule Sleepy do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :sleepy,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Hangs."
      }

    def validate(_), do: {:ok, %{}}
    def apply(_), do: Process.sleep(:infinity)
    def rollback(_), do: :ok
  end

  # Its undo hangs.
  defmodule SlowUndo do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :slow_undo,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Its undo hangs."
      }

    def validate(_), do: {:ok, %{}}
    def apply(_), do: {:ok, :token}
    def rollback(_), do: Process.sleep(:infinity)
  end

  # Its validate hangs or raises when asked to.
  defmodule Picky do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :picky,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Validation hangs or raises."
      }

    def validate(%{"hang" => true}), do: Process.sleep(:infinity)
    def validate(%{"raise" => true}), do: raise("validate blew up")
    def validate(_), do: {:ok, %{}}
    def apply(_), do: {:ok, :token}
    def rollback(_), do: :ok
  end

  # Passes admission, then raises on its second validation (inside the run,
  # before the guard): nothing was applied.
  defmodule Flaky do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :flaky,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Raises when validated again."
      }

    def validate(_) do
      case Agent.get_and_update(:exec_test_flip, &{&1, &1 + 1}) do
        0 -> {:ok, %{}}
        _ -> raise("validate blew up the second time")
      end
    end

    def apply(_), do: {:ok, Agent.update(Tally, &(&1 + 1))}
    def rollback(_), do: :ok
  end

  # Turns the kill switch on while it is being validated: the executor must
  # read the switch again before the remedy runs.
  defmodule Flipper do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :flipper,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Turns the kill switch on during validation."
      }

    def validate(_) do
      :ok = HealProbe.Executor.kill_switch(true)
      {:ok, %{}}
    end

    def apply(_), do: raise("must not run with the kill switch on")
    def rollback(_), do: :ok
  end

  # Passes admission, then (on its second validation, inside the run) turns
  # the kill switch on or ends the session: the executor must read both again
  # after that validation, right before the remedy is applied.
  defmodule LateFlipper do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :late_flipper,
        domain: :app,
        level: 2,
        reversibility: :reversible,
        blast_radius: :process,
        description: "Turns the kill switch on, or ends the session, while validated again."
      }

    def validate(%{"then" => what}) do
      %{calls: calls, live: live} = :persistent_term.get(__MODULE__)

      if :counters.get(calls, 1) == 1 do
        case what do
          "kill" -> :ok = HealProbe.Executor.kill_switch(true)
          "end" -> :atomics.put(live, 1, 0)
        end
      end

      :counters.add(calls, 1, 1)
      {:ok, %{}}
    end

    def apply(_), do: raise("must not run once the switch is on or the session ended")
    def rollback(_), do: :ok
  end

  setup do
    start_supervised!(%{id: Tally, start: {Agent, :start_link, [fn -> 0 end, [name: Tally]]}})
    pair = Envelope.generate_keypair(:ml_dsa_87)
    pinned = %{"healer-1" => %{algorithm: :ml_dsa_87, public: pair.public}}

    start_supervised!(
      {HealProbe.Remedies,
       [
         Tally,
         Stuck,
         Sleepy,
         SlowUndo,
         Flipper,
         LateFlipper,
         Picky,
         Flaky,
         HealProbe.Remedy.RestartChild
       ]}
    )

    start_supervised!(
      {Executor,
       patient: "p", healer_keys: pinned, max_treatments_per_minute: 4, run_timeout_ms: 200}
    )

    %{pair: pair}
  end

  defp step(overrides) do
    now = DateTime.utc_now()

    struct!(
      %TreatmentStep{
        treatment_id: "t1",
        step_index: 0,
        patient: "p",
        action: :ACTION_APPLY,
        remedy: "tally",
        params: JSON.to_struct(%{"by" => 2}),
        issued_at: Convert.timestamp(now),
        expires_at: Convert.timestamp(DateTime.add(now, 60)),
        nonce: :crypto.strong_rand_bytes(16),
        session_id: "sess"
      },
      overrides
    )
  end

  defp send_step(pair, overrides \\ []),
    do: Executor.handle(Envelope.sign(step(overrides), "healer-1", pair), "sess")

  defp tally, do: Agent.get(Tally, & &1)

  test "a step issued for another session, or for none, is refused as a replay", %{pair: pair} do
    for {step_session, link_session} <- [
          {"old", "sess"},
          {"", "sess"},
          {"sess", nil},
          {"sess", ""}
        ] do
      envelope = Envelope.sign(step(session_id: step_session), "healer-1", pair)

      assert %TreatmentResult{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_REPLAY} =
               Executor.handle(envelope, link_session)
    end

    assert tally() == 0
  end

  test "a future-dated step that ran can't run again on the session after a restart", %{
    pair: pair
  } do
    now = DateTime.utc_now()
    # Issued ahead of this probe's clock (allowed up to 30 s), so a nonce store
    # started after the first run is older than the step: only the session stops it.
    envelope =
      Envelope.sign(
        step(
          issued_at: Convert.timestamp(DateTime.add(now, 20)),
          expires_at: Convert.timestamp(DateTime.add(now, 80))
        ),
        "healer-1",
        pair
      )

    assert %TreatmentResult{outcome: :OUTCOME_APPLIED} = Executor.handle(envelope, "sess")
    assert tally() == 2

    pinned = :sys.get_state(Executor).keys
    stop_supervised!(Executor)
    start_supervised!({Executor, patient: "p", healer_keys: pinned})

    assert %TreatmentResult{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_REPLAY} =
             Executor.handle(envelope, "sess-after-restart")

    assert tally() == 2
  end

  test "an admitted step runs; its undo_ref rolls it back", %{pair: pair} do
    assert %TreatmentResult{outcome: :OUTCOME_APPLIED, undo_ref: ref, treatment_id: "t1"} =
             send_step(pair)

    assert byte_size(ref) == 32
    assert tally() == 2

    assert %TreatmentResult{outcome: :OUTCOME_ROLLED_BACK} =
             send_step(pair, action: :ACTION_ROLLBACK, undo_ref: ref, step_index: 1, params: nil)

    assert tally() == 0

    # The same undo_ref can't be used twice.
    assert %TreatmentResult{
             outcome: :OUTCOME_REJECTED,
             reject_reason: :REJECT_REASON_INVALID_PARAMS
           } =
             send_step(pair, action: :ACTION_ROLLBACK, undo_ref: ref, params: nil)
  end

  test "undo data is bounded by count and age; a forgotten ref is refused", %{pair: pair} do
    pinned = :sys.get_state(Executor).keys
    stop_supervised!(Executor)

    start_supervised!(
      {Executor,
       patient: "p",
       healer_keys: pinned,
       max_treatments_per_minute: 50,
       max_undo: 2,
       undo_ttl_ms: 300}
    )

    refs = for _ <- 1..3, do: send_step(pair).undo_ref
    assert map_size(:sys.get_state(Executor).undo) == 2
    rollback = &send_step(pair, action: :ACTION_ROLLBACK, undo_ref: &1, params: nil)

    # The oldest was forgotten: its rollback is refused and nothing runs.
    assert %TreatmentResult{
             outcome: :OUTCOME_REJECTED,
             reject_reason: :REJECT_REASON_INVALID_PARAMS
           } = rollback.(Enum.at(refs, 0))

    assert tally() == 6
    assert %TreatmentResult{outcome: :OUTCOME_ROLLED_BACK} = rollback.(Enum.at(refs, 2))
    assert tally() == 4

    # Past its age the rest is forgotten too.
    Process.sleep(350)

    assert %TreatmentResult{reject_reason: :REJECT_REASON_INVALID_PARAMS} =
             rollback.(Enum.at(refs, 1))

    assert :sys.get_state(Executor).undo == %{}
    assert tally() == 4
  end

  test "a step that ran before a restart is refused after it (expired)", %{pair: pair} do
    pinned = %{"healer-1" => %{algorithm: :ml_dsa_87, public: pair.public}}
    now = DateTime.utc_now()
    stop_supervised!(Executor)

    start_supervised!(
      {Executor, patient: "p", healer_keys: pinned, started_at: DateTime.add(now, -120)}
    )

    envelope =
      Envelope.sign(step(issued_at: Convert.timestamp(DateTime.add(now, -60))), "healer-1", pair)

    assert %TreatmentResult{outcome: :OUTCOME_APPLIED} = Executor.handle(envelope, "sess")
    assert tally() == 2

    # A restart empties the nonce store; the step was issued before it started.
    stop_supervised!(Executor)
    start_supervised!({Executor, patient: "p", healer_keys: pinned})

    assert %TreatmentResult{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_EXPIRED} =
             Executor.handle(envelope, "sess")

    assert tally() == 2
  end

  test "steps valid for over 300 s or issued in the future are refused", %{pair: pair} do
    now = DateTime.utc_now()

    for overrides <- [
          [expires_at: Convert.timestamp(DateTime.add(now, 600))],
          [
            issued_at: Convert.timestamp(DateTime.add(now, 120)),
            expires_at: Convert.timestamp(DateTime.add(now, 180))
          ]
        ] do
      assert %TreatmentResult{reject_reason: :REJECT_REASON_EXPIRED} = send_step(pair, overrides)
    end

    assert tally() == 0
  end

  test "after 10 bad signatures in a minute, steps are refused unverified until it passes",
       %{pair: pair} do
    other = Envelope.generate_keypair(:ml_dsa_87)

    for _ <- 1..10 do
      assert %{reject_reason: :REJECT_REASON_BAD_SIGNATURE} =
               Executor.handle(Envelope.sign(step([]), "healer-1", other), "sess")
    end

    assert %{reject_reason: :REJECT_REASON_RATE_LIMITED} = send_step(pair)
    assert tally() == 0

    # A minute later they count no more.
    :sys.replace_state(Executor, fn st ->
      %{st | bad_signatures: Enum.map(st.bad_signatures, &DateTime.add(&1, -61))}
    end)

    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair)
  end

  test "a step refused unverified past the cutoff never runs later in the session", %{pair: pair} do
    other = Envelope.generate_keypair(:ml_dsa_87)

    for _ <- 1..10,
        do: Executor.handle(Envelope.sign(step([]), "healer-1", other), "sess")

    genuine = Envelope.sign(step([]), "healer-1", pair)

    assert %{reject_reason: :REJECT_REASON_RATE_LIMITED} =
             Executor.handle(genuine, "sess")

    :sys.replace_state(Executor, fn st ->
      %{st | bad_signatures: Enum.map(st.bad_signatures, &DateTime.add(&1, -61))}
    end)

    # The same envelope once the cutoff has passed: a replay, and nothing ran.
    assert %{reject_reason: :REJECT_REASON_REPLAY} = Executor.handle(genuine, "sess")
    assert tally() == 0

    # Another step still runs, and on a new session nothing is remembered.
    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair)

    assert %{reject_reason: :REJECT_REASON_REPLAY} =
             Executor.handle(Envelope.sign(step([]), "healer-1", pair), "new")

    assert {"new", remembered} = :sys.get_state(Executor).refused
    assert MapSet.size(remembered) == 0
  end

  test "past 1000 remembered refusals, every step of the session is refused", %{pair: pair} do
    :sys.replace_state(Executor, fn st ->
      %{st | refused: {"sess", MapSet.new(1..1000)}}
    end)

    assert %{reject_reason: :REJECT_REASON_RATE_LIMITED} = send_step(pair)
    assert tally() == 0
  end

  test "each admission check refuses, in order, and nothing runs", %{pair: pair} do
    other = Envelope.generate_keypair(:ml_dsa_87)
    past = Convert.timestamp(DateTime.add(DateTime.utc_now(), -120))

    assert %{reject_reason: :REJECT_REASON_BAD_SIGNATURE} =
             Executor.handle(Envelope.sign(step([]), "healer-1", other), "sess")

    assert %{reject_reason: :REJECT_REASON_PATIENT_MISMATCH} = send_step(pair, patient: "q")
    assert %{reject_reason: :REJECT_REASON_EXPIRED} = send_step(pair, expires_at: past)

    assert %{reject_reason: :REJECT_REASON_UNKNOWN_REMEDY} =
             send_step(pair, remedy: "format_disk")

    assert %{reject_reason: :REJECT_REASON_INVALID_PARAMS} =
             send_step(pair, params: JSON.to_struct(%{"by" => -1}))

    nonce = :crypto.strong_rand_bytes(16)
    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair, nonce: nonce)
    assert %{reject_reason: :REJECT_REASON_REPLAY} = send_step(pair, nonce: nonce)

    :ok = Executor.kill_switch(true)
    assert %{reject_reason: :REJECT_REASON_KILL_SWITCH} = send_step(pair)
    :ok = Executor.kill_switch(false)

    assert tally() == 2
  end

  test "a step refused past the session check spends its nonce: sent again, it's a replay",
       %{pair: pair} do
    killed = Envelope.sign(step([]), "healer-1", pair)
    :ok = Executor.kill_switch(true)
    assert %{reject_reason: :REJECT_REASON_KILL_SWITCH} = Executor.handle(killed, "sess")
    :ok = Executor.kill_switch(false)
    assert %{reject_reason: :REJECT_REASON_REPLAY} = Executor.handle(killed, "sess")

    # A step refused at the session check keeps it: it wasn't this
    # session's step, and it never ran.
    elsewhere = Envelope.sign(step([]), "healer-1", pair)
    assert %{reject_reason: :REJECT_REASON_REPLAY} = Executor.handle(elsewhere, "other")
    assert %{outcome: :OUTCOME_APPLIED} = Executor.handle(elsewhere, "sess")
    assert tally() == 2
  end

  test "the local rate limit holds", %{pair: pair} do
    for _ <- 1..4, do: assert(%{outcome: :OUTCOME_APPLIED} = send_step(pair))
    assert %{reject_reason: :REJECT_REASON_RATE_LIMITED} = send_step(pair)
  end

  test "a remedy that raises or exits while applying is not answered: its outcome is unknown",
       %{pair: pair} do
    # It changed something before it raised, so "failed" (nothing changed)
    # would be wrong: the healer ends the treatment interrupted instead.
    assert :unknown = send_step(pair, params: JSON.to_struct(%{"boom" => true}))
    assert :unknown = send_step(pair, params: JSON.to_struct(%{"late_call" => true}))
    assert tally() == 2

    # The probe carries on.
    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair)
  end

  test "a crash before the remedy is applied is still a failure", %{pair: pair} do
    # The second validation (in Remedies.run, before the guard) raises.
    {:ok, _} = Agent.start_link(fn -> 0 end, name: :exec_test_flip)

    assert %{outcome: :OUTCOME_FAILED, detail: "RuntimeError"} =
             send_step(pair, remedy: "flaky", params: nil)

    assert tally() == 0
  end

  test "an error term's data never reaches the healer, only its type", %{pair: pair} do
    assert %{outcome: :OUTCOME_FAILED, detail: "db_down"} =
             send_step(pair, params: JSON.to_struct(%{"leak" => true}))
  end

  test "a remedy whose linked helper crashes ends its step unanswered; the executor and its state stay",
       %{pair: pair} do
    executor = Process.whereis(Executor)
    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair)

    # It died while applying: what it changed is unknown.
    assert :unknown = send_step(pair, params: JSON.to_struct(%{"link_crash" => true}))

    assert Process.whereis(Executor) == executor

    # The rate limit still counts both steps: two more, then refused.
    for _ <- 1..2, do: assert(%{outcome: :OUTCOME_APPLIED} = send_step(pair))
    assert %{reject_reason: :REJECT_REASON_RATE_LIMITED} = send_step(pair)
  end

  test "a forward-only remedy applies but can't be rolled back", %{pair: pair} do
    {:ok, sup} =
      Supervisor.start_link([{Agent, fn -> :v1 end}],
        strategy: :one_for_one,
        name: :exec_test_sup
      )

    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)
    params = JSON.to_struct(%{"supervisor" => "exec_test_sup", "child" => "Elixir.Agent"})

    assert %{outcome: :OUTCOME_APPLIED, undo_ref: ref} =
             send_step(pair, remedy: "restart_child", params: params)

    assert %{outcome: :OUTCOME_FAILED, detail: "forward_only"} =
             send_step(pair,
               remedy: "restart_child",
               action: :ACTION_ROLLBACK,
               undo_ref: ref,
               params: nil
             )

    unknown =
      JSON.to_struct(%{
        "supervisor" => "no_such_sup_#{System.unique_integer([:positive])}",
        "child" => "x"
      })

    assert %{reject_reason: :REJECT_REASON_INVALID_PARAMS} =
             send_step(pair, remedy: "restart_child", params: unknown)
  end

  test "without pinned keys nothing runs" do
    stop_supervised!(Executor)
    start_supervised!({Executor, patient: "p"})
    pair = Envelope.generate_keypair(:ml_dsa_87)
    assert %{reject_reason: :REJECT_REASON_BAD_SIGNATURE} = send_step(pair)
    assert tally() == 0
  end

  test "rollbacks must name the remedy they undo; odd actions and envelopes are refused", %{
    pair: pair
  } do
    %{undo_ref: ref} = send_step(pair)

    assert %{reject_reason: :REJECT_REASON_INVALID_PARAMS} =
             send_step(pair,
               action: :ACTION_ROLLBACK,
               undo_ref: ref,
               remedy: "stuck",
               params: nil
             )

    assert %{reject_reason: :REJECT_REASON_INVALID_PARAMS} =
             send_step(pair, action: :ACTION_UNSPECIFIED)

    garbage = %Heals.V1.SignedEnvelope{
      payload: <<255, 255>>,
      key_id: "healer-1",
      signature: "x",
      algorithm: "ml-dsa-87"
    }

    assert %{
             outcome: :OUTCOME_REJECTED,
             reject_reason: :REJECT_REASON_BAD_SIGNATURE,
             treatment_id: ""
           } = Executor.handle(garbage, "sess")
  end

  test "an undo that fails is reported as failed, and is used up", %{pair: pair} do
    %{undo_ref: ref} = send_step(pair, remedy: "stuck", params: nil)
    undo = [remedy: "stuck", action: :ACTION_ROLLBACK, undo_ref: ref, params: nil]

    assert %{outcome: :OUTCOME_FAILED, detail: "stuck"} = send_step(pair, undo)

    # A rollback that failed can't be run a second time.
    assert %{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_INVALID_PARAMS} =
             send_step(pair, undo)
  end

  test "a validate that hangs or raises refuses only that step", %{pair: pair} do
    executor = Process.whereis(Executor)
    started = System.monotonic_time(:millisecond)

    assert %{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_INVALID_PARAMS} =
             send_step(pair, remedy: "picky", params: JSON.to_struct(%{"hang" => true}))

    # Within the deadline (run_timeout_ms: 200), not the call's own timeout.
    assert System.monotonic_time(:millisecond) - started < 1_000

    assert %{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_INVALID_PARAMS} =
             send_step(pair, remedy: "picky", params: JSON.to_struct(%{"raise" => true}))

    # The executor (and its nonce store) carried on.
    assert Process.whereis(Executor) == executor
    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair, remedy: "picky", params: nil)
  end

  test "keys come from public key files; a bad file stops the probe from starting" do
    dir = Path.join(System.tmp_dir!(), "heals-exec-keys-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    :ok =
      HealProtocol.Keys.generate(
        Path.join(dir, "h.key.json"),
        Path.join(dir, "h.pub.json"),
        "healer-1"
      )

    {:ok, {_, pair}} = HealProtocol.Keys.read_private(Path.join(dir, "h.key.json"))

    stop_supervised!(Executor)
    start_supervised!({Executor, patient: "p", healer_keys: [Path.join(dir, "h.pub.json")]})
    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair)

    stop_supervised!(Executor)

    assert {:error, _} =
             start_supervised(
               {Executor, patient: "p", healer_keys: [Path.join(dir, "missing.json")]}
             )
  end

  test "the public kill switch", %{pair: pair} do
    :ok = HealProbe.kill_switch(true)
    assert %{reject_reason: :REJECT_REASON_KILL_SWITCH} = send_step(pair)
    :ok = HealProbe.kill_switch(false)
  end

  test "a kill switch turned on at runtime survives an executor restart", %{pair: pair} do
    :ok = HealProbe.kill_switch(true)
    on_exit(fn -> HealProbe.kill_switch(false) end)

    # A crash: the supervisor starts a new executor with the same options.
    old = Process.whereis(Executor)
    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
    wait_for(fn -> Process.whereis(Executor) not in [nil, old] end)

    assert %{reject_reason: :REJECT_REASON_KILL_SWITCH} = send_step(pair)

    # A fresh start with kill_switch: false doesn't turn it off either.
    stop_supervised!(Executor)
    start_supervised!({Executor, patient: "p", healer_keys: pinned(pair), kill_switch: false})
    assert %{reject_reason: :REJECT_REASON_KILL_SWITCH} = send_step(pair)

    :ok = HealProbe.kill_switch(false)
    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair)
  end

  test "a kill switch turned on while the executor is down holds once it starts", %{pair: pair} do
    on_exit(fn -> HealProbe.kill_switch(false) end)
    stop_supervised!(Executor)
    :ok = HealProbe.kill_switch(true)
    start_supervised!({Executor, patient: "p", healer_keys: pinned(pair)})
    assert %{reject_reason: :REJECT_REASON_KILL_SWITCH} = send_step(pair)
  end

  defp pinned(pair), do: %{"healer-1" => %{algorithm: :ml_dsa_87, public: pair.public}}

  defp wait_for(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_for(fun, tries - 1)
    end
  end

  test "a remedy that hangs is stopped at the deadline and not answered: its outcome is unknown",
       %{pair: pair} do
    # A failure would have the healer record the treatment as rolled back
    # while the remedy's change may be in place.
    assert :unknown = send_step(pair, remedy: "sleepy", params: nil)

    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair)
  end

  test "a remedy that fails after it changed something is not answered", %{pair: pair} do
    # A failure would tell the healer nothing changed, so it would close the
    # treatment as rolled back; unanswered, it ends interrupted.
    assert :unknown = send_step(pair, params: JSON.to_struct(%{"partial" => true}))
    assert %{outcome: :OUTCOME_APPLIED} = send_step(pair)
  end

  test "a rollback that overruns its deadline is not answered either", %{pair: pair} do
    assert %{outcome: :OUTCOME_APPLIED, undo_ref: ref} =
             send_step(pair, remedy: "slow_undo", params: nil)

    assert :unknown =
             send_step(pair,
               remedy: "slow_undo",
               action: :ACTION_ROLLBACK,
               undo_ref: ref,
               params: nil
             )
  end

  test "the kill switch is read again right before the remedy runs", %{pair: pair} do
    assert %TreatmentResult{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_KILL_SWITCH} =
             send_step(pair, remedy: "flipper", params: JSON.to_struct(%{}))

    :ok = Executor.kill_switch(false)
  end

  test "the kill switch and the session are read again after the run's own validation",
       %{pair: pair} do
    live = :atomics.new(1, [])
    :persistent_term.put(LateFlipper, %{calls: :counters.new(1, []), live: live})

    on_exit(fn ->
      :persistent_term.erase(LateFlipper)
      HealProbe.kill_switch(false)
    end)

    :atomics.put(live, 1, 1)
    live? = fn -> :atomics.get(live, 1) == 1 end
    params = JSON.to_struct(%{"then" => "kill"})
    envelope = Envelope.sign(step(remedy: "late_flipper", params: params), "healer-1", pair)

    assert %TreatmentResult{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_KILL_SWITCH} =
             Executor.handle(envelope, "sess", live?)

    :ok = Executor.kill_switch(false)
    :persistent_term.put(LateFlipper, %{calls: :counters.new(1, []), live: live})
    params = JSON.to_struct(%{"then" => "end"})
    envelope = Envelope.sign(step(remedy: "late_flipper", params: params), "healer-1", pair)

    assert %TreatmentResult{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_REPLAY} =
             Executor.handle(envelope, "sess", live?)
  end

  test "a step still queued when its session ends, or its caller gave up, is refused, not run",
       %{pair: pair} do
    live = :atomics.new(1, [])
    :atomics.put(live, 1, 1)
    live? = fn -> :atomics.get(live, 1) == 1 end
    sign = &Envelope.sign(step(&1), "healer-1", pair)

    # "sleepy" holds the executor until its deadline; the next step waits.
    hold =
      Task.async(fn -> Executor.handle(sign.(remedy: "sleepy", params: nil), "sess", live?) end)

    Process.sleep(30)
    queued = Task.async(fn -> Executor.handle(sign.([]), "sess", live?) end)
    # This caller gives up (dies) while its step is queued.
    {gone, ref} = spawn_monitor(fn -> Executor.handle(sign.([]), "sess") end)
    Process.sleep(30)

    :atomics.put(live, 1, 0)
    Process.exit(gone, :kill)
    assert_receive {:DOWN, ^ref, :process, ^gone, :killed}

    assert :unknown = Task.await(hold)

    assert %TreatmentResult{outcome: :OUTCOME_REJECTED, reject_reason: :REJECT_REASON_REPLAY} =
             Task.await(queued)

    # The executor has handled the dead caller's step too by now.
    :sys.get_state(Executor)
    assert tally() == 0
  end

  test "turning the kill switch on never waits for a running step", %{pair: pair} do
    task = Task.async(fn -> send_step(pair, remedy: "sleepy", params: JSON.to_struct(%{})) end)
    Process.sleep(50)

    {micros, :ok} = :timer.tc(fn -> Executor.kill_switch(true) end)
    assert micros < 50_000

    assert :unknown = Task.await(task)
    assert %{reject_reason: :REJECT_REASON_KILL_SWITCH} = send_step(pair)
    :ok = Executor.kill_switch(false)
  end

  describe "a refused envelope's payload is never decoded unchecked" do
    import Bitwise

    defp ld(num, bin), do: <<num <<< 3 ||| 2>> <> varint(byte_size(bin)) <> bin
    defp varint(n) when n < 128, do: <<n>>
    defp varint(n), do: <<(n &&& 127) ||| 128>> <> varint(n >>> 7)

    # Readable ids, then params repeating a singular field: decoding merges
    # the repeats with `++`, quadratic in their number.
    defp quadratic do
      one = ld(6, ld(1, <<0x1A, 0>>))
      params = ld(1, ld(1, "k") <> ld(2, :binary.copy(one, 20_000)))
      TreatmentStep.encode(%TreatmentStep{treatment_id: "t-x", step_index: 3}) <> ld(6, params)
    end

    defp forged(payload),
      do: %Heals.V1.SignedEnvelope{
        payload: payload,
        key_id: "healer-1",
        signature: "x",
        algorithm: "ml-dsa-87"
      }

    test "a bad signature is answered without decoding the payload" do
      ok = TreatmentStep.encode(%TreatmentStep{treatment_id: "t-ok", step_index: 1})

      assert %TreatmentResult{treatment_id: "", step_index: 0, outcome: :OUTCOME_REJECTED} =
               Executor.handle(forged(ok), "sess")

      {us, result} = :timer.tc(fn -> Executor.handle(forged(quadratic()), "sess") end)
      assert %{treatment_id: "", reject_reason: :REJECT_REASON_BAD_SIGNATURE} = result
      assert us < 1_000_000
    end

    test "a refusal before admission decodes only a payload past the wire check" do
      ok = TreatmentStep.encode(%TreatmentStep{treatment_id: "t-ok", step_index: 1})

      assert %{treatment_id: "t-ok", step_index: 1} =
               Executor.refuse(forged(ok), :rate_limited)

      {us, result} = :timer.tc(fn -> Executor.refuse(forged(quadratic()), :rate_limited) end)
      assert %{treatment_id: "", reject_reason: :REJECT_REASON_RATE_LIMITED} = result
      assert us < 1_000_000
    end
  end
end
