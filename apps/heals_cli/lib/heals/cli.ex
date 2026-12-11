defmodule Heals.CLI do
  @moduledoc """
  `heals`: answer a healer's approval requests from a terminal.

      heals approvals [--patient <name>]     pending requests you may see
      heals show <id>                        one request, in full
      heals approve <id> [--reason <text>] [--steps-hash <hash>]
      heals deny <id> --reason <text>
      heals whoami
      heals kill-switch on|off

  Configuration, from the environment or flags:

    * `HEALS_URL` / `--url`: the approvals API (default
      `https://localhost:7490`);
    * `HEALS_CA` / `--ca`: the CA file that signed the healer's certificate
      (required for https: the connection is verified against it only);
    * `HEALS_TOKEN_FILE` / `--token-file`: a file holding your personal
      token (keep it mode 0600), or `HEALS_TOKEN`. Never on the command line.

  `approve` fetches the request first and prints the steps and their hash,
  then approves exactly that hash. With `--steps-hash` it approves only if
  the request still has the hash you were shown (by `heals show`). `--json`
  prints the API's answer as it is.
  """

  @default_url "https://localhost:7490"

  @usage """
  usage: heals <command> [options]

    approvals [--patient <name>]          pending requests you may see
    show <id>                             one request, in full
    approve <id> [--reason <text>] [--steps-hash <hash>]
    deny <id> --reason <text>
    whoami
    kill-switch on|off

  options: --url <url> (HEALS_URL, default #{@default_url})
           --ca <file> (HEALS_CA, required for https)
           --token-file <file> (HEALS_TOKEN_FILE; or HEALS_TOKEN)
           --json
  """

  @switches [
    url: :string,
    ca: :string,
    token_file: :string,
    patient: :string,
    reason: :string,
    steps_hash: :string,
    json: :boolean,
    help: :boolean
  ]

  @doc "The escript's entry point."
  @spec main([String.t()], (non_neg_integer() -> no_return())) :: :ok | no_return()
  def main(argv, halt \\ &System.halt/1) do
    case run(argv, System.get_env(), &Heals.HTTP.request/5) do
      {:ok, text} ->
        IO.puts(text)

      {:error, text} ->
        IO.puts(:stderr, text)
        halt.(1)
    end
  end

  @doc """
  Runs a command with an environment and an HTTP function
  (`Heals.HTTP.request/5`'s shape): `{:ok, text}` or `{:error, text}`.
  """
  @spec run([String.t()], map(), function()) :: {:ok, String.t()} | {:error, String.t()}
  def run(argv, env, http) do
    case OptionParser.parse(argv, strict: @switches) do
      {opts, args, []} ->
        if opts[:help] == true or args in [[], ["help"]],
          do: {:ok, @usage},
          else: with_config(args, opts, env, http)

      {_opts, _args, bad} ->
        {:error, "unknown option #{bad |> hd() |> elem(0)}\n\n" <> @usage}
    end
  end

  defp with_config(args, opts, env, http) do
    with {:ok, token, warning} <- token(opts, env) do
      ctx = %{
        url: String.trim_trailing(opts[:url] || env["HEALS_URL"] || @default_url, "/"),
        ca: opts[:ca] || env["HEALS_CA"],
        token: token,
        http: http,
        json: opts[:json] == true
      }

      case command(args, opts, ctx) do
        {:ok, text} when warning != nil -> {:ok, warning <> "\n" <> text}
        other -> other
      end
    end
  end

  # The token from a file (preferred) or the environment; never argv.
  defp token(opts, env) do
    case opts[:token_file] || env["HEALS_TOKEN_FILE"] do
      nil ->
        case env["HEALS_TOKEN"] do
          t when is_binary(t) and t != "" -> {:ok, t, nil}
          _ -> {:error, "no token: set HEALS_TOKEN_FILE (or --token-file), or HEALS_TOKEN"}
        end

      path ->
        read_token(path)
    end
  end

  defp read_token(path) do
    case File.read(path) do
      {:ok, text} ->
        token = String.trim(text)

        if token == "",
          do: {:error, "the token file is empty: #{path}"},
          else: {:ok, token, perms(path)}

      {:error, why} ->
        {:error, "can't read the token file #{path}: #{:file.format_error(why)}"}
    end
  end

  # A warning when others may read the token file.
  defp perms(path) do
    case File.stat(path) do
      {:ok, %{mode: mode}} when Bitwise.band(mode, 0o077) != 0 ->
        "warning: #{path} can be read by others; chmod 600 it"

      _ ->
        nil
    end
  end

  # --- Commands -------------------------------------------------------------

  defp command(["approvals"], opts, ctx) do
    query = if p = opts[:patient], do: "?patient=" <> URI.encode_www_form(p), else: ""

    with {:ok, %{"approvals" => list} = body} <- call(ctx, :get, "/v1/approvals" <> query) do
      cond do
        ctx.json -> {:ok, encode(body)}
        list == [] -> {:ok, "No pending approval requests."}
        true -> {:ok, Enum.map_join(list, "\n", &line/1)}
      end
    end
  end

  defp command(["show", id], _opts, ctx) do
    with {:ok, r} <- call(ctx, :get, "/v1/approvals/" <> seg(id)) do
      {:ok, if(ctx.json, do: encode(r), else: detail(r))}
    end
  end

  defp command(["approve", id], opts, ctx) do
    with {:ok, r} <- call(ctx, :get, "/v1/approvals/" <> seg(id)),
         :ok <- pinned(opts[:steps_hash], r),
         {:ok, result} <-
           call(ctx, :post, "/v1/approvals/#{seg(id)}/approve", %{
             steps_hash: r["steps_hash"],
             reason: opts[:reason]
           }) do
      shown = "Approving:\n" <> steps(r) <> "\n  steps hash #{r["steps_hash"]}\n"
      {:ok, if(ctx.json, do: encode(result), else: shown <> outcome(result))}
    end
  end

  defp command(["deny", id], opts, ctx) do
    case opts[:reason] do
      reason when is_binary(reason) and reason != "" ->
        with {:ok, result} <-
               call(ctx, :post, "/v1/approvals/#{seg(id)}/deny", %{
                 reason: reason,
                 steps_hash: opts[:steps_hash]
               }) do
          {:ok, if(ctx.json, do: encode(result), else: outcome(result))}
        end

      _ ->
        {:error, "deny needs --reason"}
    end
  end

  defp command(["whoami"], _opts, ctx) do
    with {:ok, me} <- call(ctx, :get, "/v1/whoami") do
      roles = Enum.map_join(me["roles"] || [], " ", &"#{&1["scope"]}=#{&1["role"]}")

      {:ok,
       if(ctx.json,
         do: encode(me),
         else:
           "#{me["id"]} (#{me["name"]})\n  roles: #{roles}\n  kill switch: #{onoff(me["kill_switch"])}"
       )}
    end
  end

  defp command(["kill-switch", state], _opts, ctx) when state in ["on", "off"] do
    with {:ok, result} <- call(ctx, :post, "/v1/kill-switch", %{on: state == "on"}) do
      {:ok, "Kill switch #{onoff(result["kill_switch"])}."}
    end
  end

  defp command(_args, _opts, _ctx), do: {:error, @usage}

  defp onoff(true), do: "on"
  defp onoff(_), do: "off"

  # An id goes into a path: only what a request id can hold.
  defp seg(id), do: URI.encode(id, &URI.char_unreserved?/1)

  defp pinned(nil, _r), do: :ok
  defp pinned(hash, %{"steps_hash" => hash}), do: :ok

  defp pinned(_hash, _r),
    do: {:error, "the request's steps changed since you were shown them: run heals show again"}

  # --- HTTP -----------------------------------------------------------------

  defp call(ctx, method, path, body \\ nil) do
    headers = [{"authorization", "Bearer " <> ctx.token}, {"accept", "application/json"}]
    body = body && JSON.encode!(Map.reject(body, fn {_k, v} -> is_nil(v) end))

    case ctx.http.(method, ctx.url <> path, headers, body, ca: ctx.ca) do
      {:ok, status, resp} when status in 200..299 ->
        case JSON.decode(resp) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, _} -> {:error, "the healer's answer is not JSON"}
        end

      {:ok, status, resp} ->
        {:error, refusal(status, resp)}

      {:error, text} ->
        {:error, text}
    end
  end

  @reasons %{
    "unauthorized" => "the token was not accepted (wrong, revoked or expired)",
    "not_found" => "no such request (or you have no role for its patient)",
    "forbidden" => "you don't have the role for this",
    "self_approval" => "you proposed this treatment: someone else must approve it",
    "already_decided" => "you have already answered this request",
    "stale_steps" => "the steps changed since you were shown them",
    "steps_hash_required" => "the steps hash is required",
    "reason_required" => "a reason is required",
    "expired" => "the request expired: nothing was applied",
    "void" => "the plan changed, so this request is void; a new one will be made if needed",
    "needs_direct_approver" => "one approval must come from someone signed in to the healer"
  }

  defp refusal(429, _resp), do: "refused (429): too many requests, try again shortly"

  defp refusal(status, resp) do
    code =
      case JSON.decode(resp) do
        {:ok, %{"error" => e}} when is_binary(e) -> e
        _ -> "http_#{status}"
      end

    "refused (#{status}): " <> Map.get(@reasons, code, code)
  end

  # --- Text -----------------------------------------------------------------

  defp encode(term), do: JSON.encode!(term)

  defp line(r) do
    got = r["required"] - r["remaining"]

    "#{r["id"]}  #{r["patient"]}  level #{r["level"]} #{rev(r["reversible"])}  " <>
      "#{Enum.map_join(r["steps"] || [], ", ", & &1["remedy"])}  " <>
      "approvals #{got}/#{r["required"]}  expires #{r["expires_at"]}"
  end

  defp rev(true), do: "reversible"
  defp rev(_), do: "forward-only"

  defp detail(r) do
    incident = r["incident"] || %{}
    proposer = r["proposer"] || %{}
    gate = r["gate"] || %{}

    """
    Request #{r["id"]}  (#{r["state"]})
      patient      #{r["patient"]}
      incident     #{incident["id"] || "-"}: #{incident["kind"]} #{incident["source"]} #{incident["subject"]}
                   #{incident["signal_count"]} signal(s), first #{incident["first_seen_at"]}, last #{incident["last_seen_at"]}
      verdict      #{get_in(r, ["verdict", "verdict"])} (last failure #{get_in(r, ["verdict", "last_failure_at"])})
      proposed by  #{proposer["origin"]} #{proposer["runbook"]} #{proposer["by"]}
      gate         #{gate["decision"]}: #{gate["why"]}
      level        #{r["level"]}, #{rev(r["reversible"])}
    #{steps(r)}
      steps hash   #{r["steps_hash"]}
      approvals    #{r["required"] - r["remaining"]} of #{r["required"]}
    #{decisions(r["decisions"] || [])}  expires      #{r["expires_at"]}
      advice       #{r["advice"] || "-"}
      timeline     #{Enum.map_join(r["timeline"] || [], ", ", &"#{&1["seq"]} #{&1["event"]}")}\
    """
  end

  defp steps(r) do
    (r["steps"] || [])
    |> Enum.with_index(1)
    |> Enum.map_join("\n", fn {s, i} ->
      about =
        [
          s["reversibility"],
          s["level"] && "level #{s["level"]}",
          s["blast_radius"] && "blast radius #{s["blast_radius"]}"
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(", ")

      "  step #{i}       #{s["remedy"]} #{JSON.encode!(s["params"] || %{})}  (#{about})"
    end)
  end

  defp decisions(list) do
    Enum.map_join(list, "", fn d ->
      "  #{if d["decision"] == "deny", do: "denied by  ", else: "approved by"} #{d["approver"]} via #{d["channel"]} at #{d["at"]}" <>
        if(d["reason"], do: ": #{d["reason"]}", else: "") <> "\n"
    end)
  end

  defp outcome(%{"state" => "approved"}), do: "Approved: the treatment starts now."

  defp outcome(%{"state" => "pending", "remaining" => n}),
    do: "Recorded: #{n} more approval(s) needed."

  defp outcome(%{"state" => "denied"}), do: "Denied: the treatment will not run."
  defp outcome(other), do: encode(other)
end
