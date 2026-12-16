defmodule Healer.Approvals.Webhook.Chat do
  @moduledoc """
  The text of a chat webhook's messages (`Healer.Approvals.Webhook`,
  `format: "chat"`): a request when it is made and when it ends, and a
  patient's security freeze and its lift.

  Plain text with code quotes, which Slack, Mattermost and Rocket.Chat all
  show. Anything that came from outside the healer's own config (incident
  kind, source and subject, which detectors and probes set; step
  parameters, filled from them; names and reasons people gave) is quoted
  (`code/2`): `&`, `<` and `>` escaped as Slack asks, backticks and control
  characters replaced, cut to a bound. Inside a code quote neither Slack
  nor Mattermost turns text into a mention or a link, so a crafted alert
  label can't page a channel or put a link in front of the people on call.
  A message is at most #{3_500} bytes.
  """

  @field_bytes 160
  @reason_bytes 400
  @max_steps 8
  @max_bytes 3_500

  @doc "The message for a request event (`:requested` or `:updated`)."
  @spec request(:requested | :updated, map()) :: String.t()
  def request(:requested, r) do
    security = if r["security"] == true, do: ", security", else: ""
    needs = approvals(r["required"])

    [
      "heals: *approval needed* for #{code(r["patient"])}#{security}: #{needs}",
      code(r["reason"], @reason_bytes),
      incident(r["incident"]),
      steps(r["steps"]),
      "Answer before #{time(r["expires_at"])}: " <>
        "`heals approve #{r["id"]}` or `heals deny #{r["id"]} --reason \"...\"`"
    ]
    |> finish()
  end

  def request(:updated, r) do
    runbook = get_in(r, ["proposer", "runbook"])
    what = if runbook, do: " (#{code(runbook)})", else: ""

    ["heals: request for #{code(r["patient"])}#{what} #{ended(r)}", "Request `#{r["id"]}`"]
    |> finish()
  end

  @doc "The message for a freeze (`:frozen`) or its lift (`:lifted`)."
  @spec notice(:frozen | :lifted, map()) :: String.t()
  def notice(:frozen, %{patient: p, incident: i}) do
    [
      "heals: #{code(p)} is *frozen* for auto-heal by a security incident: " <>
        "#{code(i.kind)} from #{code(i.source)}#{about(i.subject)}.",
      "Every treatment of #{code(p)} waits for a person until someone lifts the freeze: " <>
        "`heals lift #{plain(p)} --reason \"...\"` (role lift_freeze).",
      "Incident `#{i.id}`"
    ]
    |> finish()
  end

  def notice(:lifted, %{patient: p, by: by} = info) do
    reason = if info[:reason], do: ": " <> code(info[:reason], @reason_bytes), else: ""

    ("heals: #{code(p)}'s security freeze was lifted by #{code(by)}#{reason}. " <>
       "Its treatments may run without people again.")
    |> List.wrap()
    |> finish()
  end

  def notice(:grant, %{what: what, grant: g} = info) do
    who = Enum.map_join(g.signed_by, ", ", &code(&1["id"]))
    scope = g.patients |> Enum.take(@max_steps) |> Enum.map_join(", ", &code/1)

    line =
      case what do
        :granted ->
          "heals: #{who} granted heals to act without asking for #{scope}" <>
            " (#{g.kind} grant, up to level #{g.max_level}, at most #{g.max_heals} heals) until #{time(g.until)}."

        :heal ->
          "heals: acted on #{code(info[:patient])} under grant `#{g.id}` (#{g.heals}/#{g.max_heals}): " <>
            "#{code(info[:outcome])}."

        :narrowed ->
          "heals: grant `#{g.id}` no longer covers #{code(info[:patient])}: #{code(info[:reason])}."

        :ended ->
          "heals: grant `#{g.id}` for #{scope} ended (#{code(g.ended_reason, @reason_bytes)}) " <>
            "after #{g.heals} heals. People are asked again."
      end

    [line, "Revoke: `heals grant revoke #{g.id} --reason \"...\"`"]
    |> then(&if(what == :ended, do: [line], else: &1))
    |> finish()
  end

  defp approvals(1), do: "1 approval"
  defp approvals(n) when is_integer(n), do: "#{n} approvals, from different people"
  defp approvals(_), do: "approval"

  defp incident(%{} = i) do
    count = if is_integer(i["signal_count"]), do: ", #{i["signal_count"]} signal(s)", else: ""

    "Incident: #{code(i["kind"])} from #{code(i["source"])}#{about(i["subject"])}#{count}"
  end

  defp incident(_), do: nil

  defp about(s) when is_binary(s) and s != "", do: " about #{code(s)}"
  defp about(_), do: ""

  defp steps(list) when is_list(list) and list != [] do
    shown =
      list
      |> Enum.take(@max_steps)
      |> Enum.with_index(1)
      |> Enum.map(fn {st, n} ->
        level = if is_integer(st["level"]), do: ", level #{st["level"]}", else: ""

        "#{n}. #{code(st["remedy"])} #{code(params(st["params"]))} " <>
          "(#{undo(st["reversibility"])}#{level})"
      end)

    more = if length(list) > @max_steps, do: ["and #{length(list) - @max_steps} more"], else: []
    Enum.join(["Steps:" | shown] ++ more, "\n")
  end

  defp steps(_), do: nil

  defp params(%{} = p) when map_size(p) == 0, do: "{}"
  defp params(%{} = p), do: Jason.encode!(p)
  defp params(_), do: "{}"

  defp undo("reversible"), do: "reversible"
  defp undo("forward_only"), do: "forward-only"
  defp undo(other) when is_binary(other), do: plain(other)
  defp undo(_), do: "reversibility unknown"

  defp ended(%{"state" => "approved"} = r), do: "*approved* by #{who(r, "approve")}."
  defp ended(%{"state" => "denied"} = r), do: "*denied* by #{who(r, "deny")}."
  defp ended(%{"state" => "expired"}), do: "*expired*: nobody approved in time."
  defp ended(%{"state" => "void"}), do: "is *void*: what it asked for no longer holds."
  defp ended(%{"state" => s}), do: "is now #{code(s)}."

  defp who(r, decision) do
    names =
      for %{"decision" => ^decision, "approver" => a} <- r["decisions"] || [], do: code(a)

    if names == [], do: "someone", else: Enum.join(names, ", ")
  end

  defp time(%DateTime{} = t), do: Calendar.strftime(t, "%H:%M UTC on %d %b")

  defp time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> time(t)
      _ -> "it expires"
    end
  end

  defp time(_), do: "it expires"

  @doc """
  Outside text as a code quote: escaped (`&`, `<`, `>`), backticks and
  control characters replaced, cut to `bytes`.
  """
  @spec code(term(), pos_integer()) :: String.t()
  def code(text, bytes \\ @field_bytes)
  def code(nil, _bytes), do: "`-`"
  def code(text, bytes), do: "`" <> plain(text, bytes) <> "`"

  defp plain(text, bytes \\ @field_bytes) do
    text
    |> to_string()
    |> String.replace(~r/[\x00-\x1f\x7f`]/u, "'")
    |> cut(bytes)
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp cut(s, bytes) when byte_size(s) <= bytes, do: s

  # Backs off to a whole UTF-8 character.
  defp cut(s, bytes) do
    kept = binary_part(s, 0, bytes)
    if String.valid?(kept), do: kept <> "...", else: cut(s, bytes - 1)
  end

  defp finish(lines) do
    text = lines |> Enum.reject(&is_nil/1) |> Enum.join("\n")
    if byte_size(text) <= @max_bytes, do: text, else: cut(text, @max_bytes - 3)
  end
end
