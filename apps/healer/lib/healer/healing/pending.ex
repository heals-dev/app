defmodule Healer.Healing.Pending do
  @moduledoc """
  Owns the table where `Healer.Healing` coalesces incident updates (the
  newest state of each incident that waits to be considered). It lives
  apart from `Healer.Healing`, so a restart of the healer's healing process
  doesn't race on the table; `Healer.Healing` clears it when it starts,
  since the messages for the old entries died with the old process.
  """
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    :ets.new(__MODULE__, [:named_table, :public, :set])
    {:ok, nil}
  end
end
