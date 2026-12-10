defmodule PatientZero.FaultsTest do
  # The patient is one application with named processes, so these tests
  # share it and run one at a time.
  use ExUnit.Case, async: false

  alias PatientZero.{EventSink, Faults, OrderQueue, Payments}

  @moduletag :capture_log

  setup do
    on_exit(fn ->
      Faults.clear_all()
      Supervisor.restart_child(PatientZero.Supervisor, PatientZero.Orders.Supervisor)
      eventually(fn -> EventSink.mailbox_len() == 0 end)
    end)
  end

  describe "crash loop" do
    test "a poison order makes OTP give up, and the orders subtree stays down" do
      Faults.inject(:crash_loop)

      eventually(fn -> not PatientZero.status().orders_running end)

      # OTP restarted the worker and gave up; the poison survived all of it.
      assert OrderQueue.poisoned?()
      assert :crash_loop in Faults.active()

      # New orders pile up behind it.
      :ok = OrderQueue.push(order("ord_after"))
      assert OrderQueue.depth() == 2
    end

    test "heals with quarantine_message then restart_child" do
      Faults.inject(:crash_loop)
      eventually(fn -> not PatientZero.status().orders_running end)
      :ok = OrderQueue.push(order("ord_waiting"))
      dead_before = length(OrderQueue.dead_letters())

      assert {:ok, {:quarantine_message, %{poison: true}}} = HealProbe.run(:quarantine_message)

      assert {:ok, _} =
               HealProbe.run(:restart_child, %{
                 supervisor: PatientZero.Supervisor,
                 child: PatientZero.Orders.Supervisor
               })

      eventually(fn -> OrderQueue.depth() == 0 end)
      assert %{orders_running: true, faults: []} = PatientZero.status()
      assert length(OrderQueue.dead_letters()) == dead_before + 1
    end

    test "quarantine is reversible: rollback puts the same order back at the head" do
      :ok = Supervisor.terminate_child(PatientZero.Supervisor, PatientZero.Orders.Supervisor)
      Faults.inject(:crash_loop)
      dead_before = OrderQueue.dead_letters()

      {:ok, {:quarantine_message, poison} = token} = HealProbe.run(:quarantine_message)
      assert OrderQueue.dead_letters() == dead_before ++ [poison]

      assert :ok = HealProbe.rollback(token)
      assert OrderQueue.dead_letters() == dead_before
      assert {:ok, ^poison} = OrderQueue.peek()
    end
  end

  describe "slow dependency" do
    test "charges time out while the fault is on, and recover when it's off" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:patient_zero, :payment, :charge]])

      Faults.inject(:slow_dependency)
      assert {:error, :timeout} = Payments.charge(10)

      assert_receive {[:patient_zero, :payment, :charge], ^ref, %{duration: _},
                      %{result: :timeout}}

      Faults.clear(:slow_dependency)
      assert {:ok, "ch_" <> _} = Payments.charge(10)
      assert_receive {[:patient_zero, :payment, :charge], ^ref, _, %{result: :ok}}
    end
  end

  describe "mailbox leak" do
    test "the event sink falls behind while the fault is on, and drains when it's off" do
      Faults.inject(:mailbox_leak)
      for i <- 1..200, do: EventSink.record({:page_view, i})

      assert EventSink.mailbox_len() > 100

      Faults.clear(:mailbox_leak)
      eventually(fn -> EventSink.mailbox_len() == 0 end)
    end
  end

  defp order(id), do: %{id: id, amount: 10, poison: false}

  defp eventually(fun, timeout \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_eventually(fun, deadline)
  end

  defp do_eventually(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met in time")

      true ->
        Process.sleep(20)
        do_eventually(fun, deadline)
    end
  end
end
