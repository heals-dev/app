defmodule PatientZero.AppTest do
  # Uses the running application, so not async.
  use ExUnit.Case, async: false

  alias PatientZero.{EventSink, Faults, Gateway, OrderQueue, Payments}
  alias PatientZero.Remedy.QuarantineMessage

  import PatientZero.Eventually

  @moduletag :capture_log

  setup do
    on_exit(fn ->
      Faults.clear_all()
      Supervisor.restart_child(PatientZero.Supervisor, PatientZero.Orders.Supervisor)
    end)
  end

  describe "the application" do
    test "registers exactly the three remedies patient zero allows" do
      assert Enum.map(HealProbe.remedies(), & &1.name) |> Enum.sort() ==
               [:open_circuit, :quarantine_message, :restart_child, :smoke_noop]
    end

    test "the probe collects signals but has no healer in tests" do
      assert Process.whereis(HealProbe.Collector)
      refute Process.whereis(HealProbe.Link)
      assert PatientZero.Symptoms.payment_timed_out?(%{}, %{result: :timeout})
      refute PatientZero.Symptoms.payment_timed_out?(%{}, %{result: :ok})
    end

    test "starts healthy, with traffic off in tests" do
      assert %{orders_running: true, faults: [], queue_depth: 0} = PatientZero.status()
      assert Process.whereis(PatientZero.Traffic) == nil
    end

    test "status reports every vital sign" do
      assert PatientZero.status() |> Map.keys() |> Enum.sort() ==
               [:dead_letters, :faults, :orders_running, :queue_depth, :sink_mailbox]
    end
  end

  describe "the order worker" do
    test "processes good orders in order and emits telemetry for each" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:patient_zero, :order, :processed]])

      for {id, amount} <- [{"w1", 11}, {"w2", 22}, {"w3", 33}],
          do: OrderQueue.push(%{id: id, amount: amount, poison: false})

      for amount <- [11, 22, 33] do
        assert_receive {[:patient_zero, :order, :processed], ^ref, %{amount: ^amount}, _}, 1_000
      end

      assert OrderQueue.depth() == 0
    end
  end

  describe "quarantine_message" do
    test "takes no params" do
      assert {:ok, %{}} = QuarantineMessage.validate(%{})
      assert {:error, {:invalid_params, %{id: "x"}}} = QuarantineMessage.validate(%{id: "x"})

      assert {:error, {:invalid_params, %{id: "x"}}} =
               HealProbe.run(:quarantine_message, %{id: "x"})
    end

    test "on an empty queue it fails cleanly" do
      eventually(fn -> OrderQueue.depth() == 0 end)
      assert {:error, :empty} = HealProbe.run(:quarantine_message)
    end

    test "is a reversible, level 2 app remedy with a process-sized blast radius" do
      assert {:ok, %{domain: :app, level: 2, reversibility: :reversible, blast_radius: :process}} =
               HealCore.Remedy.descriptor(QuarantineMessage)
    end
  end

  describe "fault switches" do
    test "all/0 lists the three faults, and none is active at start" do
      assert Faults.all() == [:crash_loop, :slow_dependency, :mailbox_leak]
      assert Faults.active() == []
    end

    test "flag faults show up in active/0 and in the knobs they turn" do
      assert Faults.gateway_latency_ms() < 100
      assert Faults.sink_delay_ms() == 0

      Faults.inject(:slow_dependency)
      Faults.inject(:mailbox_leak)

      assert Enum.sort(Faults.active()) == [:mailbox_leak, :slow_dependency]
      assert Faults.gateway_latency_ms() >= 1_000
      assert Faults.sink_delay_ms() > 0
    end

    test "clear_all turns everything off, including the crash loop" do
      :ok = Supervisor.terminate_child(PatientZero.Supervisor, PatientZero.Orders.Supervisor)
      Enum.each(Faults.all(), &Faults.inject/1)
      assert Enum.sort(Faults.active()) == Enum.sort(Faults.all())

      Faults.clear_all()
      assert Faults.active() == []
    end

    test "an unknown fault is rejected" do
      not_a_fault = String.to_atom("meteor_strike")
      assert_raise FunctionClauseError, fn -> Faults.inject(not_a_fault) end
    end
  end

  describe "payments" do
    test "the gateway returns a charge id quickly when healthy" do
      assert {:ok, "ch_" <> _} = Gateway.charge(10)
    end

    test "a healthy charge reports :ok telemetry with a duration" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:patient_zero, :payment, :charge]])
      assert {:ok, _} = Payments.charge(5)
      assert_receive {[:patient_zero, :payment, :charge], ^ref, %{duration: d}, %{result: :ok}}
      assert d > 0
    end

    test "a timed-out charge doesn't leave the gateway task running" do
      Faults.inject(:slow_dependency)
      before = length(Task.Supervisor.children(PatientZero.TaskSupervisor))

      assert {:error, :timeout} = Payments.charge(10)
      assert length(Task.Supervisor.children(PatientZero.TaskSupervisor)) == before
    end
  end

  describe "traffic" do
    test "produces orders, payments and events once started" do
      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:patient_zero, :order, :processed],
          [:patient_zero, :payment, :charge]
        ])

      start_supervised!(PatientZero.Traffic)

      assert_receive {[:patient_zero, :order, :processed], ^ref, _, _}, 1_000
      assert_receive {[:patient_zero, :payment, :charge], ^ref, _, %{result: :ok}}, 1_000
      eventually(fn -> EventSink.mailbox_len() == 0 end)
    end
  end
end
