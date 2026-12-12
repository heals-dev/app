defmodule Healer.HTTP.Watchdog do
  @moduledoc """
  Closes a connection of the approvals API or of HTTP ingest whose request
  doesn't arrive in time: its headers and body must be in within
  `request_timeout_ms` (`Healer.HTTP.Deadline`) of the connection's accept,
  or of the end of its previous request's answer. Bandit's `read_timeout`
  bounds only the silence between two reads, and a read blocks the
  connection's process, so the deadline is kept from outside it.

  Each connection's process holds an entry in `Healer.HTTP.DeadlineRegistry`
  (its own pid as the key; its listener and deadline in monotonic ms as the
  value, `:none` while its request is being handled), gone with the process. Every
  `interval_ms` (config `:http_watchdog`, default #{1_000}) this process kills
  the connections whose deadline has passed: the socket closes with them.
  """
  use GenServer

  alias Healer.HTTP.Deadline

  @registry Healer.HTTP.DeadlineRegistry

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Sets the calling connection's deadline: `request_timeout_ms` of
  `listener` from now. A process that is no connection of a listener
  (`listener` nil) has none.
  """
  @spec arm(atom() | nil) :: :ok
  def arm(nil), do: :ok

  def arm(listener) do
    at = now() + Deadline.timeout_ms(listener)

    case Registry.register(@registry, self(), {listener, at}) do
      {:ok, _} -> :ok
      {:error, {:already_registered, _}} -> set({listener, at})
    end
  end

  @doc "Arms the calling connection again, for its next request."
  @spec rearm() :: :ok
  def rearm do
    case Registry.lookup(@registry, self()) do
      [{_, {listener, _}}] -> arm(listener)
      _ -> :ok
    end
  end

  @doc "The request is in: no deadline while it is handled."
  @spec disarm() :: :ok
  def disarm do
    case Registry.lookup(@registry, self()) do
      [{_, {listener, _}}] -> set({listener, :none})
      _ -> :ok
    end
  end

  @doc "The calling connection's deadline (monotonic ms), if it has one."
  @spec deadline() :: integer() | nil
  def deadline do
    case Registry.lookup(@registry, self()) do
      [{_, {_, at}}] when is_integer(at) -> at
      _ -> nil
    end
  end

  defp set(value) do
    {_, _} = Registry.update_value(@registry, self(), fn _ -> value end)
    :ok
  end

  @doc "Kills the connections past their deadline now; how many."
  @spec sweep() :: non_neg_integer()
  def sweep do
    now = now()

    @registry
    |> Registry.select([
      {{:"$1", :"$2", {:_, :"$3"}}, [{:is_integer, :"$3"}, {:"=<", :"$3", now}], [:"$2"]}
    ])
    |> Enum.count(&Process.exit(&1, :kill))
  end

  @impl true
  def init(_opts) do
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule()
    {:noreply, state}
  end

  defp schedule do
    ms = Application.get_env(:healer, :http_watchdog, [])[:interval_ms] || 1_000
    Process.send_after(self(), :sweep, ms)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
