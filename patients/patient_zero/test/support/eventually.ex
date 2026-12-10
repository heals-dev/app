defmodule PatientZero.Eventually do
  @moduledoc "Polls a condition until it holds or a timeout passes, for tests on a live app."
  import ExUnit.Assertions, only: [flunk: 1]

  @spec eventually((-> boolean()), pos_integer()) :: :ok
  def eventually(fun, timeout \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("condition not met in time")
      true -> sleep_then(20, fn -> poll(fun, deadline) end)
    end
  end

  defp sleep_then(ms, fun) do
    Process.sleep(ms)
    fun.()
  end
end
