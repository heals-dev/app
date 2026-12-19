# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Sink.RSS do
  @moduledoc """
  Writes an RSS 2.0 feed of the most recent records, rewritten in full each
  time. The file can be served by the install or read over the team's own
  network. External in the sense that others may read it.

  Options:
    * `path` (required): the feed file.
    * `title` (optional): the channel title. Default "heals".
    * `link` (optional): the channel link. Default "https://heals.dev".
    * `max_items` (optional): how many items to keep. Default 50.
  """

  @behaviour Reporter.Sink

  alias Reporter.{EntryId, Record}

  @impl true
  def init(%{path: path} = opts) when is_binary(path) do
    with :ok <- File.mkdir_p(Path.dirname(path)) do
      {:ok,
       %{
         path: path,
         title: Map.get(opts, :title, "heals"),
         link: Map.get(opts, :link, "https://heals.dev"),
         max_items: Map.get(opts, :max_items, 50),
         items: []
       }}
    end
  end

  def init(_opts), do: {:error, :missing_path}

  @impl true
  def write(%Record{} = record, state) do
    item = %{
      guid: EntryId.for_record(record),
      title: title(record),
      description: description(record),
      pub_date:
        record.at
        |> DateTime.to_unix()
        |> DateTime.from_unix!()
        |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
    }

    items = Enum.take([item | state.items], state.max_items)
    state = %{state | items: items}

    case write_file(state) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, reason}
    end
  end

  defp title(%Record{kind: kind, signal: signal}) do
    [to_string(kind), signal] |> Enum.reject(&is_nil/1) |> Enum.join(": ")
  end

  defp description(%Record{} = r) do
    [
      r.verdict && "Verdict: #{r.verdict}",
      r.remedy && "Remedy: #{r.remedy}",
      r.recipe && "Recipe: #{r.recipe}",
      r.postmortem && r.postmortem,
      stack_line(r.stack)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp stack_line(stack) when map_size(stack) == 0, do: nil

  defp stack_line(stack) do
    "Stack: " <> Enum.map_join(stack, ", ", fn {k, v} -> "#{k} #{v}" end)
  end

  defp write_file(%{path: path, title: title, link: link, items: items}) do
    body =
      Enum.map_join(items, "", fn i ->
        """
          <item>
            <title>#{escape(i.title)}</title>
            <guid isPermaLink="false">#{escape(i.guid)}</guid>
            <pubDate>#{i.pub_date}</pubDate>
            <description>#{escape(i.description)}</description>
          </item>
        """
      end)

    feed = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0">
      <channel>
        <title>#{escape(title)}</title>
        <link>#{escape(link)}</link>
        <description>What heals saw and decided.</description>
    #{body}  </channel>
    </rss>
    """

    tmp = path <> ".tmp"

    with :ok <- File.write(tmp, feed) do
      File.rename(tmp, path)
    end
  end

  @doc false
  def escape(nil), do: ""

  def escape(text) do
    text
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
