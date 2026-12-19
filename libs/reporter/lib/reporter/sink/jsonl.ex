# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Sink.JSONL do
  @moduledoc """
  Writes each record as one JSON object per line, appended to a file. It is an
  internal sink: the file stays on this install.

  Options: `path` (required), the file to append to.
  """

  @behaviour Reporter.Sink

  alias Reporter.Record

  @impl true
  def init(%{path: path}) when is_binary(path) do
    case File.mkdir_p(Path.dirname(path)) do
      :ok -> {:ok, %{path: path}}
      {:error, reason} -> {:error, reason}
    end
  end

  def init(_opts), do: {:error, :missing_path}

  @impl true
  def write(%Record{} = record, %{path: path} = state) do
    line = record |> Record.to_map() |> JSON.encode!()

    case File.write(path, line <> "\n", [:append]) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, reason}
    end
  end
end
