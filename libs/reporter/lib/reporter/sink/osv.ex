# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Sink.OSV do
  @moduledoc """
  Writes one entry file per record, in the shape of an OSV record (the format
  used for open source vulnerabilities): an identifier, a summary, a plain
  body in `details`, the stack as `affected` entries, and the record's own
  fields under `database_specific`. Agents know the shape; people read the
  `summary` and `details`.

  Options:
    * `dir` (required): the folder for the entry files, one `HEALS-*.json` each.
  """

  @behaviour Reporter.Sink

  alias Reporter.{EntryId, Record}

  @impl true
  def init(%{dir: dir}) when is_binary(dir) do
    with :ok <- File.mkdir_p(dir), do: {:ok, %{dir: dir}}
  end

  def init(_opts), do: {:error, :missing_dir}

  @impl true
  def write(%Record{} = record, %{dir: dir} = state) do
    id = EntryId.for_record(record)
    path = Path.join(dir, id <> ".json")
    tmp = path <> ".tmp"

    entry = %{
      id: id,
      published: DateTime.to_iso8601(record.at),
      summary: summary(record),
      details: details(record),
      affected: affected(record.stack),
      database_specific: %{
        kind: to_string(record.kind),
        signal: record.signal,
        remedy: record.remedy,
        verdict: record.verdict,
        recipe: record.recipe
      }
    }

    entry = %{
      entry
      | database_specific: Map.reject(entry.database_specific, fn {_k, v} -> is_nil(v) end)
    }

    with :ok <- File.write(tmp, JSON.encode!(entry)),
         :ok <- File.rename(tmp, path) do
      {:ok, state}
    end
  end

  defp summary(%Record{kind: kind, signal: signal}) do
    [to_string(kind), signal] |> Enum.reject(&is_nil/1) |> Enum.join(": ")
  end

  defp details(%Record{} = r) do
    [
      r.postmortem,
      r.verdict && "Verdict: #{r.verdict}.",
      r.remedy && "Remedy: #{r.remedy}.",
      r.detail
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp affected(stack) do
    Enum.map(stack, fn {name, version} ->
      %{package: %{ecosystem: "heals-stack", name: name}, versions: [%{introduced: version}]}
    end)
  end
end
