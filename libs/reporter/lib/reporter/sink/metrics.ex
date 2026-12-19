# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Sink.Metrics do
  @moduledoc """
  An internal sink: counts records by kind and detail level, and writes them in
  the Prometheus text format to a file for the node exporter's textfile
  collector. Only counts leave the sink; no record text is written.

  Options:
    * `path` (required): the metrics file, for example
      `/var/lib/node_exporter/heals_reporter.prom`.
  """

  @behaviour Reporter.Sink

  alias Reporter.Record

  @impl true
  def init(%{path: path} = _opts) when is_binary(path) do
    with :ok <- File.mkdir_p(Path.dirname(path)), do: {:ok, %{path: path, counts: %{}}}
  end

  def init(_opts), do: {:error, :missing_path}

  @impl true
  def write(%Record{kind: kind}, state) do
    counts = Map.update(state.counts, to_string(kind), 1, &(&1 + 1))
    state = %{state | counts: counts}

    body =
      Enum.map_join(counts, "", fn {kind, n} ->
        ~s(heals_reporter_records_total{kind="#{kind}"} #{n}\n)
      end)

    text =
      "# HELP heals_reporter_records_total Records the reporter has written, by kind.\n" <>
        "# TYPE heals_reporter_records_total counter\n" <> body

    tmp = state.path <> ".tmp"

    with :ok <- File.write(tmp, text),
         :ok <- File.rename(tmp, state.path) do
      {:ok, state}
    end
  end
end
