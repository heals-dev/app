defmodule Healer.Healing.EdgesTest do
  @moduledoc "The executor and orchestrator when things go wrong around them."
  use Healer.DataCase, async: false

  alias Healer.Healing
  alias Healer.Healing.{Executor, IntentLog, Signer, Treatment}

  @moduletag :capture_log

  setup do
    healing = Application.fetch_env!(:healer, :healing)

    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(healing, step_timeout_ms: 300, settle_ms: 100, grace_ms: 0)
    )

    on_exit(fn -> Application.put_env(:healer, :healing, healing) end)
    :ok
  end

  defp treatment(p, steps, state \\ "approved") do
    Repo.insert!(%Treatment{
      patient: p,
      runbook: "edge",
      level: 2,
      steps: steps,
      state: state,
      decision: "auto"
    })
  end

  defp wait_state(id, state) do
    eventually(fn -> Repo.get!(Treatment, id).state == state end, 3_000)
    Repo.get!(Treatment, id)
  end

  defp events(id), do: id |> IntentLog.for_treatment() |> Enum.map(& &1.event)

  test "a step no probe can take times out and the treatment rolls back", %{patient: p} do
    t = treatment(p, [%{"remedy" => "bump", "params" => %{}, "reversibility" => "reversible"}])
    {:ok, _} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})

    t = wait_state(t.id, "rolled_back")
    assert [%{"outcome" => "no answer"}] = t.steps
    assert events(t.id) == ~w(apply_intent not_sent step_failed rollback_intent rolled_back)
  end

  test "an executor that crashes leaves the treatment interrupted", %{patient: p} do
    # A remedy name that isn't a string can't be put on the wire: the executor crashes mid-step.
    t = treatment(p, [%{"remedy" => 42, "params" => %{}, "reversibility" => "reversible"}])

    {:ok, _} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})

    t = wait_state(t.id, "interrupted")
    assert t.reason == "executor crashed"
    assert "interrupted" in events(t.id)
  end

  test "treatments left mid-flight by a previous run are interrupted at startup", %{patient: p} do
    t = treatment(p, [%{"remedy" => "bump", "params" => %{}}], "applying")
    ref = Process.monitor(Process.whereis(Healing))
    GenServer.stop(Healing)
    assert_receive {:DOWN, ^ref, _, _, _}
    eventually(fn -> is_pid(Process.whereis(Healing)) end)

    assert %{state: "interrupted"} = Repo.get!(Treatment, t.id)
  end

  test "approving something that isn't waiting", %{patient: p} do
    assert {:error, :not_found} = Healing.approve(Ecto.UUID.generate())
    t = treatment(p, [%{"remedy" => "bump", "params" => %{}}], "kept")
    assert {:error, {:not_awaiting, "kept"}} = Healing.approve(t.id)
  end

  test "without a signing key the healer can't sign" do
    signing = Application.fetch_env!(:healer, :signing)

    try do
      Application.put_env(:healer, :signing, key_file: nil)
      assert :ok = Signer.load()
      refute Signer.ready?()
      assert {:error, :no_signing_key} = Signer.sign(%Heals.V1.TreatmentStep{})
    after
      Application.put_env(:healer, :signing, signing)
      :ok = Signer.load()
    end

    assert Signer.ready?()
    assert Signer.public_file("/k/healer.key.json") == "/k/healer.pub.json"
  end
end
