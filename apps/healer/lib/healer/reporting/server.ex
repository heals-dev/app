# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Healer.Reporting.Server do
  @moduledoc """
  Holds the open reporter sinks and sends each record through them. Started
  only when reporting is switched on (`config :healer, :reporting`). A sink
  that fails is logged; the healer carries on.
  """

  use GenServer
  require Logger

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Sends a reporter record to the open sinks, without waiting."
  def send_record(record), do: GenServer.cast(__MODULE__, {:record, record})

  @impl true
  def init(opts) do
    settings = Keyword.get(opts, :sinks, [])

    case Reporter.open(settings) do
      {:ok, sinks} ->
        # Listen for the healer's events once the sinks are open, so the server hears them.
        Healer.Reporting.attach()
        {:ok, %{sinks: sinks}}
      {:error, reason} -> {:stop, {:reporting_settings, reason}}
    end
  end

  @impl true
  def handle_cast({:record, record}, %{sinks: sinks} = state) do
    {sinks, failures} = Reporter.emit(record, sinks)

    Enum.each(failures, fn {module, reason} ->
      Logger.warning("reporter sink #{inspect(module)} failed: #{Reporter.Strip.clean(inspect(reason))}")
    end)

    {:noreply, %{state | sinks: sinks}}
  end
end
