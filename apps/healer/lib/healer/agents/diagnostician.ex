defmodule Healer.Agents.Diagnostician do
  @moduledoc """
  The Diagnostician (`docs/25-agents.md`): a tool-calling loop over the
  read-only tools (`Healer.Agents.Tools`, Jido actions) that ends in a
  diagnosis: root cause, tags, confidence, the tool calls it rests on
  (`evidence`), and a summary for the on-call person.

  Bounded: at most `max_tool_calls` calls (default 8) and `max_turns` model
  turns (default 10). A diagnosis that cites a call it didn't make is
  marked ungrounded (`grounded: false`); evals count that against it.
  """
  @behaviour Healer.Agent

  alias Healer.Agent
  alias Healer.Agents.{Prompt, Tools}

  @impl true
  def name, do: "diagnostician"

  @impl true
  def role, do: :diagnose

  @impl true
  def run(%{incident: incident}, ctx) do
    {mod, opts} = ctx.model
    tools = Map.get(ctx, :tools, Tools.all())

    messages = [
      %{role: "system", content: Prompt.diagnostician()},
      %{
        role: "user",
        content:
          "Diagnose this incident.\n" <>
            Prompt.data(
              "the incident",
              Tools.encode(
                Map.take(incident, [:patient, :kind, :source, :subject, :severity, :signal_count])
              )
            )
      }
    ]

    state = %{
      messages: messages,
      usage: Agent.zero(),
      calls: [],
      turns: 0,
      max_calls: Map.get(ctx, :max_tool_calls, 8),
      max_turns: Map.get(ctx, :max_turns, 10),
      retried: false
    }

    loop(state, mod, opts, Tools.specs(tools), %{incident: incident}, tools)
  end

  defp loop(%{turns: t, max_turns: m} = s, _mod, _opts, _specs, _tctx, _tools) when t >= m,
    do: {:error, :too_many_turns, usage(s)}

  defp loop(s, mod, opts, specs, tctx, tools) do
    # Past the call budget the model gets no tools: it must conclude.
    offered = if length(s.calls) >= s.max_calls, do: [], else: specs

    case mod.chat(s.messages, offered, opts) do
      {:ok, reply} ->
        s = %{s | usage: Agent.add(s.usage, reply.usage), turns: s.turns + 1}

        case reply.tool_calls do
          [_ | _] = calls when offered != [] ->
            s |> tools(calls, tctx, tools) |> loop(mod, opts, specs, tctx, tools)

          _ ->
            conclude(s, reply.text, mod, opts, specs, tctx, tools)
        end

      {:error, why} ->
        {:error, why, usage(s)}
    end
  end

  defp tools(s, calls, tctx, tools) do
    room = s.max_calls - length(s.calls)
    {run, skipped} = Enum.split(calls, max(room, 0))

    assistant = %{role: "assistant", content: "", tool_calls: calls}

    answers =
      Enum.map(run, fn c ->
        {status, text} = Tools.call(c.name, c.args, tctx, tools)

        {c, status,
         %{
           role: "tool",
           tool_call_id: c.id,
           # The id, where the model reads it: it cites it as evidence.
           content: "tool call id: #{c.id}\n" <> Prompt.data("tool #{c.name}", text)
         }}
      end)

    over =
      Enum.map(skipped, fn c ->
        %{
          role: "tool",
          tool_call_id: c.id,
          content: ~s({"error": "tool call budget spent; conclude now"})
        }
      end)

    %{
      s
      | messages: s.messages ++ [assistant] ++ Enum.map(answers, &elem(&1, 2)) ++ over,
        calls:
          s.calls ++
            Enum.map(answers, fn {c, status, _} ->
              %{id: c.id, tool: c.name, args: c.args, ok: status == :ok}
            end)
    }
  end

  defp conclude(s, text, mod, opts, specs, tctx, tools) do
    case Prompt.json(text) do
      {:ok, d} ->
        {:ok, diagnosis(d, s.calls), usage(s)}

      :error when not s.retried ->
        ask = %{role: "user", content: "Answer with the JSON object only, as specified."}

        %{
          s
          | messages: s.messages ++ [%{role: "assistant", content: text || ""}, ask],
            retried: true
        }
        |> loop(mod, opts, specs, tctx, tools)

      :error ->
        {:error, :unparseable, usage(s)}
    end
  end

  defp diagnosis(d, calls) do
    ids = MapSet.new(calls, & &1.id)
    evidence = d["evidence"] |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.take(16)
    tags = d["tags"] |> List.wrap() |> Enum.filter(&(&1 in Prompt.tags())) |> Enum.uniq()

    %{
      root_cause: text(d["root_cause"], 500),
      tags: if(tags == [], do: ["unknown"], else: tags),
      confidence: confidence(d["confidence"]),
      evidence: evidence,
      grounded: evidence != [] and Enum.all?(evidence, &MapSet.member?(ids, &1)),
      summary: text(d["summary"], 800),
      calls: calls
    }
  end

  defp text(s, n) when is_binary(s), do: Healer.LogText.cap(s, n)
  defp text(_, _), do: ""

  defp confidence(c) when is_number(c), do: c |> max(0.0) |> min(1.0) |> Kernel.*(1.0)
  defp confidence(_), do: 0.0

  defp usage(s), do: Map.put(s.usage, :tool_calls, length(s.calls))
end
