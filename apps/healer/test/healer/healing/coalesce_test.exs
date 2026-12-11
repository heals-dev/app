defmodule Healer.Healing.CoalesceTest do
  @moduledoc "A flood of signals for one incident queues one message for the healer, not one each."
  use Healer.DataCase, async: false

  alias Healer.Incidents.Incident

  @moduletag :capture_log

  setup do
    healing = Application.fetch_env!(:healer, :healing)
    Application.put_env(:healer, :healing, Keyword.put(healing, :enabled, true))
    on_exit(fn -> Application.put_env(:healer, :healing, healing) end)
    :ok
  end

  test "updates of one incident coalesce while the healer is busy" do
    pid = Process.whereis(Healer.Healing)
    :ok = :sys.suspend(pid)

    try do
      before = Process.info(pid, :message_queue_len) |> elem(1)
      id = Ecto.UUID.generate()

      for n <- 1..200 do
        incident = %Incident{id: id, status: "open", patient: "nobody", signal_count: n}

        Healer.Healing.handle_event(
          [:healer, :incident, :updated],
          %{},
          %{incident: incident},
          pid
        )
      end

      other = %Incident{id: Ecto.UUID.generate(), status: "open", patient: "nobody"}
      Healer.Healing.handle_event([:healer, :incident, :opened], %{}, %{incident: other}, pid)

      assert {:message_queue_len, len} = Process.info(pid, :message_queue_len)
      assert len - before == 2
      assert [{^id, %Incident{signal_count: 200}}] = :ets.lookup(Healer.Healing.Pending, id)
    after
      :ok = :sys.resume(pid)
    end

    # Once handled, nothing is left waiting.
    _ = :sys.get_state(pid)
    assert Healer.Healing.pending() == 0
  end
end
