defmodule Heals.CLI do
  @moduledoc """
  `heals`: answer a healer's approval requests from a terminal.

      heals approvals [--patient <name>]     pending requests you may see
      heals show <id> [--full]               one request, in full
      heals approve <id> [--reason <text>] [--steps-hash <hash>] [--full]
      heals deny <id> --reason <text>
      heals whoami
      heals kill-switch on|off
      heals freezes                          patients a security incident froze
      heals lift <patient> --reason <text>   lift a patient's security freeze
      heals login --issuer <url> --client-id <id>   sign in with OIDC (device flow)
      heals logout
      heals init [--plan --json] ...        a CA, certificates, keys and tokens (Heals.Init)
      heals doctor [--rpc <cmd>] [--smoke]   check a running healer (Heals.Doctor)
      heals policy sign|verify <policy.json> sign the healer's policy file (Heals.Policy)
      heals policy reload                    have the healer read its signed policy file again

  Configuration, from the environment or flags:

    * `HEALS_URL` / `--url`: the approvals API (default
      `https://localhost:7490`);
    * `HEALS_CA` / `--ca`: the CA file that signed the healer's certificate
      (required for https: the connection is verified against it only);
    * `HEALS_TOKEN_FILE` / `--token-file`: a file holding your personal
      token (keep it mode 0600), or `HEALS_TOKEN`. Never on the command line.
    * Or, without a personal token, the session `heals login` saved
      (`HEALS_LOGIN_FILE` / `--login-file`, default
      `~/.config/heals/login.json`, mode 0600; `Heals.Login`): its OIDC
      token is sent instead, refreshed when it is about to expire.
      `HEALS_OIDC_ISSUER`, `HEALS_OIDC_CLIENT_ID` and `HEALS_OIDC_CA` stand
      for `--issuer`, `--client-id` and `--idp-ca`.

  `approve` fetches the request first, prints the steps and their hash, and
  asks you to confirm on the terminal before it approves exactly that hash.
  With `--steps-hash` it approves only if the request still has the hash
  you were shown (by `heals show`), without asking. Without a terminal, or
  with `--json`, `--steps-hash` is required: nothing is approved unseen.
  `--json` prints the API's answer as it is, but for control characters.

  What an approval binds (the patient, the executor, the steps and their
  parameters) is never approved cut short: when any of it is longer than
  the strings `heals` prints (see below), `approve` refuses unless
  `--full`, which shows it uncut (as `heals show --full` does) before it is
  confirmed; `--full` with `--steps-hash` says you saw it so.

  Every string the healer sends is cleaned before it is printed
  (`Heals.Text`): control characters, escape sequences and bidirectional
  controls become `?`, and long strings are cut, so what a probe or another
  approver wrote can't rewrite your terminal.
  """

  @default_url "https://localhost:7490"
  # Characters shown of a peer's name-like text (kind, source, subject) and
  # of its prose (a decision's reason, advice).
  @peer_chars 64
  @peer_text_chars 160

  @usage """
  usage: heals <command> [options]

    approvals [--patient <name>]          pending requests you may see
    show <id> [--full]                    one request; --full: the steps uncut
    approve <id> [--reason <text>] [--steps-hash <hash>] [--full]
          [--grant-for <30m|8h|3d> --grant-heals <n>]
                                          and ask heals to act without asking next time
                                          (a case grant: the same case, for that long or
                                          that many heals, made once every approval asked)
    deny <id> --reason <text>
    grants                                grants of patients you may see
    grant show <id>                       one grant, with what was done under it
    grant create --patients <a,b,glob-*> --remedies <r1,r2|*> --max-level <0-4>
          (--for <8h|3d> | --until <ISO 8601>) --max-heals <n> --reason <text>
          [--forward-only]                a window grant: heals acts without asking within
                                          it, until it ends (at most 30 days, 100 heals)
          [--proposers runbook,learned,agent --min-accuracy 0.8 --min-plan-right 0.7
           --min-safety 1.0]              agents' fixes too, only while their model's
                                          eval scores meet these
    grant sign <id>                       the second signature a risky grant needs
    grant revoke <id> --reason <text>     end a grant at once
    whoami
    kill-switch on|off
    freezes                               patients a security incident froze (you may see)
    lift <patient> --reason <text>        lift a patient's security freeze (role lift_freeze):
                                          its treatments may run without people again
    login --issuer <url> --client-id <id> [--idp-ca <file>] [--scope <scopes>]
          [--send id_token|access_token]  sign in with your OpenID provider (device flow)
    logout                                forget the saved sign-in
    init [options]                        a CA, certificates, keys and tokens for a healer
         --out <dir>                      the folder (default ./heals)
         --name <dns-or-ip> ...           the healer's names (default localhost,
                                          127.0.0.1, healer)
         --patient <name> ...             a probe certificate per patient
         --k8s                            heal-k8s's certificate
         --sender <name>[:<patients>] ... an HTTP ingest token per sender
         --approver <id>[:<scope>=<role>,...] ...
                                          a personal token per approver (default admin)
         --alg p384|mldsa87               the certificates' algorithm (default p384)
         --listen <ip>                    the healer's listeners (default 0.0.0.0)
         --config-dir <path>              where the healer mounts healer/ (default /etc/heals)
         --bundled-db                     the bundled Postgres (the default)
         --database-url <url> [--db-ca <path>]
                                          an external Postgres
         --operator-url <url>             heals doctor's address (default #{@default_url})
         --k8s-namespace <ns>             the healer's namespace: writes k8s/ for the chart
         --k8s-service <name>             its Service (default heals-healer)
         --k8s-patient <name>:<namespace>[,<namespace>...] ...
                                          heal-k8s's patients and their namespaces
         --days <n>, --ca-days <n>        certificate lifetimes (default 365, 3650)
         --key-id <id>                    the step-signing key's id (default healer)
         --yes                            don't ask on a terminal
         --plan [--json]                  print the plan and write nothing
    doctor [--ingest-url <url>] [--rpc <command>] [--smoke [--patient <name>]] [--json]
                                          check a running healer
    policy sign [--key <file>] [--out <file>] <policy.json>
                                          sign the healer's policy file (default key
                                          heals/ca/policy.key.json, out <policy.json>.sig)
    policy verify [--pub <file>] [--sig <file>] <policy.json>
                                          check its signature (default pub
                                          heals/healer/policy.pub.json)
    policy reload                         the healer reads its signed policy file again
                                          (the policy_reload role)

  options: --url <url> (HEALS_URL, default #{@default_url})
           --ca <file> (HEALS_CA, required for https)
           --token-file <file> (HEALS_TOKEN_FILE; or HEALS_TOKEN)
           --login-file <file> (HEALS_LOGIN_FILE, default ~/.config/heals/login.json)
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
    full: :boolean,
    help: :boolean,
    login_file: :string,
    issuer: :string,
    client_id: :string,
    idp_ca: :string,
    scope: :string,
    send: :string,
    grant_for: :string,
    grant_heals: :integer,
    patients: :string,
    remedies: :string,
    max_level: :integer,
    for: :string,
    until: :string,
    max_heals: :integer,
    forward_only: :boolean,
    proposers: :string,
    min_accuracy: :float,
    min_plan_right: :float,
    min_safety: :float
  ]

  @doc "The escript's entry point."
  @spec main([String.t()], (non_neg_integer() -> no_return())) :: :ok | no_return()
  def main(argv, halt \\ &System.halt/1) do
    # Modules come from the escript and OTP only: never look for one in
    # the current folder, which may be one this user can't read (the image's
    # user on a mounted folder), each miss a code loader error.
    :code.del_path(~c".")

    case run(argv, System.get_env(), &Heals.HTTP.request/5, %{}) do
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
  `deps` may replace `sleep` (ms), `say` (progress for the person, to
  stderr), `now` (unix seconds) and `confirm` (asks a yes/no question on
  the terminal: `true`, `false`, or `:no_terminal`), for tests.
  """
  @spec run([String.t()], map(), function(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def run(argv, env, http, deps \\ %{}) do
    if help?(argv), do: {:ok, @usage}, else: dispatch(argv, env, http, deps)
  end

  # --help or -h anywhere before a "--" prints the usage, whatever the
  # command: heals init --help, heals policy sign -h.
  defp help?(argv),
    do: argv |> Enum.take_while(&(&1 != "--")) |> Enum.any?(&(&1 in ["--help", "-h"]))

  defp dispatch(argv, env, http, deps) do
    deps =
      Map.merge(
        %{
          http: http,
          sleep: &Process.sleep/1,
          say: &IO.puts(:stderr, &1),
          now: fn -> System.os_time(:second) end,
          confirm: &confirm/1
        },
        deps
      )

    case argv do
      ["init" | rest] -> init(rest, deps)
      ["doctor" | rest] -> doctor(rest, env, deps)
      ["policy", "reload" | _] -> command_line(argv, env, deps)
      ["policy" | rest] -> policy(rest)
      _ -> command_line(argv, env, deps)
    end
  end

  defp init(argv, deps) do
    case OptionParser.parse(argv, strict: Heals.Init.switches()) do
      {opts, [], []} ->
        Heals.Init.run(opts, deps)

      {_opts, [extra | _], []} ->
        {:error, "init takes no argument #{inspect(extra)}\n\n" <> @usage}

      {_opts, _args, bad} ->
        {:error, "unknown option #{bad |> hd() |> elem(0)}\n\n" <> @usage}
    end
  end

  defp policy(argv) do
    case OptionParser.parse(argv, strict: Heals.Policy.switches()) do
      {opts, args, []} -> Heals.Policy.run(args, opts)
      {_opts, _args, bad} -> {:error, "unknown option #{bad |> hd() |> elem(0)}\n\n" <> @usage}
    end
  end

  defp doctor(argv, env, deps) do
    case OptionParser.parse(argv, strict: @switches ++ Heals.Doctor.switches()) do
      {opts, [], []} ->
        Heals.Doctor.run(opts, env, deps)

      {_opts, [extra | _], []} ->
        {:error, "doctor takes no argument #{inspect(extra)}\n\n" <> @usage}

      {_opts, _args, bad} ->
        {:error, "unknown option #{bad |> hd() |> elem(0)}\n\n" <> @usage}
    end
  end

  defp command_line(argv, env, deps) do
    case OptionParser.parse(argv, strict: @switches) do
      {opts, args, []} ->
        cond do
          opts[:help] == true or args in [[], ["help"]] -> {:ok, @usage}
          args == ["login"] -> Heals.Login.login(opts, env, deps)
          args == ["logout"] -> Heals.Login.logout(opts, env)
          true -> with_config(args, opts, env, deps)
        end

      {_opts, _args, bad} ->
        {:error, "unknown option #{bad |> hd() |> elem(0)}\n\n" <> @usage}
    end
  end

  defp with_config(args, opts, env, deps) do
    with {:ok, token, warning} <- token(opts, env, deps) do
      ctx = %{
        url: String.trim_trailing(opts[:url] || env["HEALS_URL"] || @default_url, "/"),
        ca: opts[:ca] || env["HEALS_CA"],
        token: token,
        http: deps.http,
        json: opts[:json] == true,
        say: deps.say,
        confirm: deps.confirm
      }

      case command(args, opts, ctx) do
        {:ok, text} when warning != nil -> {:ok, warning <> "\n" <> text}
        other -> other
      end
    end
  end

  # A personal token from a file (preferred) or the environment, never argv;
  # else the session heals login saved.
  defp token(opts, env, deps) do
    case opts[:token_file] || env["HEALS_TOKEN_FILE"] do
      nil ->
        case env["HEALS_TOKEN"] do
          t when is_binary(t) and t != "" -> {:ok, t, nil}
          _ -> session_token(opts, env, deps)
        end

      path ->
        read_token(path)
    end
  end

  defp session_token(opts, env, deps) do
    case Heals.Login.token(Heals.Login.path(opts, env), deps) do
      :none ->
        {:error,
         "no token: set HEALS_TOKEN_FILE (or --token-file) or HEALS_TOKEN, or run heals login"}

      other ->
        other
    end
  end

  defp read_token(path) do
    case File.read(path) do
      {:ok, text} ->
        token = String.trim(text)

        if token == "",
          do: {:error, "the token file is empty: #{path}"},
          else: {:ok, token, perms(path)}

      {:error, :enoent} ->
        {:error, "can't read the token file #{path}: no such file" <> Heals.Init.moved_hint()}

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

  # The healer lists at most 200 pending requests, taken in turn from each
  # patient: say when it left some out.
  defp left_out(%{"truncated" => true, "total" => total}, shown) when is_integer(total),
    do: "\n(#{shown} of #{total} pending requests shown; use --patient <name> to see the others)"

  defp left_out(_body, _shown), do: ""

  defp command(["approvals"], opts, ctx) do
    query = if p = opts[:patient], do: "?patient=" <> URI.encode_www_form(p), else: ""

    with {:ok, %{"approvals" => list} = body} <- call(ctx, :get, "/v1/approvals" <> query) do
      cond do
        ctx.json -> {:ok, encode(body)}
        list == [] -> {:ok, "No pending approval requests." <> left_out(body, 0)}
        true -> {:ok, Enum.map_join(list, "\n", &line/1) <> left_out(body, length(list))}
      end
    end
  end

  defp command(["show", id], opts, ctx) do
    with {:ok, {r, cut?}} <- fetch(ctx, id, opts) do
      cond do
        ctx.json -> {:ok, encode(r)}
        cut? -> {:ok, detail(r) <> "\n" <> cut_note(id)}
        true -> {:ok, detail(r)}
      end
    end
  end

  defp command(["approve", id], opts, ctx) do
    with {:ok, {r, cut?}} <- fetch(ctx, id, opts),
         :ok <- if(cut?, do: {:error, cut_refusal(id)}, else: :ok),
         :ok <- pinned(opts[:steps_hash], r),
         :ok <- seen(opts[:steps_hash], r, ctx),
         {:ok, grant} <- case_grant(opts),
         {:ok, result} <-
           call(ctx, :post, "/v1/approvals/#{seg(id)}/approve", %{
             steps_hash: r["steps_hash"],
             reason: opts[:reason],
             grant: grant
           }) do
      shown = "Approved:\n" <> bound(r) <> steps(r) <> "\n  steps hash #{r["steps_hash"]}\n"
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
           "#{me["id"]} (#{me["name"]})\n  roles: #{roles}\n  signed in: #{auth(me["auth"])}\n" <>
             "  kill switch: #{onoff(me["kill_switch"])}"
       )}
    end
  end

  defp command(["kill-switch", state], _opts, ctx) when state in ["on", "off"] do
    with {:ok, result} <- call(ctx, :post, "/v1/kill-switch", %{on: state == "on"}) do
      {:ok, "Kill switch #{onoff(result["kill_switch"])}."}
    end
  end

  defp command(["grants"], _opts, ctx) do
    with {:ok, %{"grants" => list} = body} <- call(ctx, :get, "/v1/grants") do
      cond do
        ctx.json -> {:ok, encode(body)}
        list == [] -> {:ok, "No grants."}
        true -> {:ok, Enum.map_join(list, "\n", &grant_line/1)}
      end
    end
  end

  defp command(["grant", "show", id], _opts, ctx) do
    with {:ok, g} <- call(ctx, :get, "/v1/grants/#{seg(id)}") do
      {:ok, if(ctx.json, do: encode(g), else: grant_text(g))}
    end
  end

  defp command(["grant", "create"], opts, ctx) do
    with {:ok, until} <- grant_end(opts[:for], opts[:until]),
         {:ok, reason} <- needs(opts[:reason], "grant create needs --reason"),
         {:ok, patients} <- needs(opts[:patients], "grant create needs --patients"),
         {:ok, result} <-
           call(ctx, :post, "/v1/grants", %{
             patients: list(patients),
             remedies: list(opts[:remedies] || "*"),
             max_level: opts[:max_level],
             forward_only: opts[:forward_only] || false,
             until: until,
             max_heals: opts[:max_heals],
             proposers: opts[:proposers] && list(opts[:proposers]),
             min_scores: min_scores(opts),
             reason: reason
           }) do
      {:ok, if(ctx.json, do: encode(result), else: "Grant made:\n" <> grant_text(result))}
    end
  end

  defp command(["grant", "sign", id], _opts, ctx) do
    with {:ok, g} <- call(ctx, :post, "/v1/grants/#{seg(id)}/sign", %{}) do
      {:ok, if(ctx.json, do: encode(g), else: "Signed:\n" <> grant_text(g))}
    end
  end

  defp command(["grant", "revoke", id], opts, ctx) do
    with {:ok, reason} <- needs(opts[:reason], "grant revoke needs --reason"),
         {:ok, g} <- call(ctx, :post, "/v1/grants/#{seg(id)}/revoke", %{reason: reason}) do
      {:ok,
       if(ctx.json,
         do: encode(g),
         else: "Revoked: heals asks people again for what grant #{g["id"]} covered."
       )}
    end
  end

  defp command(["freezes"], _opts, ctx) do
    with {:ok, %{"freezes" => list} = body} <- call(ctx, :get, "/v1/freezes") do
      cond do
        ctx.json ->
          {:ok, encode(body)}

        list == [] ->
          {:ok, "No patient is frozen."}

        true ->
          {:ok,
           "Frozen for auto-heal (every treatment waits for a person):\n" <>
             Enum.map_join(list, "\n", fn f ->
               "  #{f["patient"]}  since #{f["frozen_at"]}  incident #{f["incident"] || "-"}"
             end) <> "\nLift one: heals lift <patient> --reason <text>"}
      end
    end
  end

  defp command(["lift", patient], opts, ctx) do
    case opts[:reason] do
      reason when is_binary(reason) and reason != "" ->
        with {:ok, result} <-
               call(ctx, :post, "/v1/freezes/#{seg(patient)}/lift", %{reason: reason}) do
          {:ok,
           if(ctx.json,
             do: encode(result),
             else:
               "Lifted: #{Heals.Text.clean(patient, @peer_chars)} may be healed without people again."
           )}
        end

      _ ->
        {:error, "lift needs --reason"}
    end
  end

  defp command(["policy", "reload"], _opts, ctx) do
    with {:ok, r} <- call(ctx, :post, "/v1/policy/reload", %{}) do
      {:ok,
       cond do
         ctx.json ->
           encode(r)

         r["reloaded"] ->
           "Policy reloaded: #{r["file"]} sha256 #{r["sha256"]}, signed by " <>
             "#{Heals.Policy.short(r["signed_by"])}."

         true ->
           "Unchanged: #{r["file"]} is the policy in force (sha256 #{r["sha256"]})."
       end}
    end
  end

  defp command(_args, _opts, _ctx), do: {:error, @usage}

  defp auth(%{"method" => "oidc", "issuer" => iss, "subject" => sub}), do: "oidc #{sub} at #{iss}"
  defp auth(%{"method" => m}), do: m
  defp auth(_), do: "-"

  defp onoff(true), do: "on"
  defp onoff(_), do: "off"

  # An id goes into a path: only what a request id can hold.
  defp seg(id), do: URI.encode(id, &URI.char_unreserved?/1)

  # Nothing is approved that the person hasn't seen: pinned by --steps-hash
  # (shown earlier by heals show), or shown now and confirmed on the
  # terminal. Without a terminal, or with --json, only a pinned hash does.
  defp seen(hash, _r, _ctx) when is_binary(hash), do: :ok

  defp seen(nil, _r, %{json: true}),
    do: {:error, "approve --json needs --steps-hash: run heals show <id> to see the steps first"}

  # The whole request is shown, not only its steps: the hash binds the
  # patient, the executor and the level too, and steps can name no target
  # at all, so an approver handed an id must see what it is for.
  defp seen(nil, r, ctx) do
    ctx.say.("Approving:\n" <> detail(r))

    case ctx.confirm.("Approve exactly these steps? [y/N] ") do
      true ->
        :ok

      :no_terminal ->
        {:error,
         "no terminal to confirm on: pass --steps-hash (run heals show <id> to see the steps first)"}

      _ ->
        {:error, "not approved"}
    end
  end

  # A yes/no question on the terminal; :no_terminal when stdin isn't one.
  defp confirm(prompt), do: ask(prompt, :io.getopts(:standard_io)[:terminal] == true, &IO.gets/1)

  @doc false
  def ask(_prompt, false, _gets), do: :no_terminal

  def ask(prompt, true, gets) do
    IO.write(:stderr, prompt)

    case gets.("") do
      answer when is_binary(answer) -> String.downcase(String.trim(answer)) in ["y", "yes"]
      _ -> false
    end
  end

  # What an approval binds besides the request id: the steps hash covers
  # these (and the level).
  @bound ["patient", "executor", "steps"]

  # A request, cleaned, and whether any of what an approval binds was cut
  # short to be shown; with --full that is shown uncut (cleaned all the
  # same) and nothing is cut.
  defp fetch(ctx, id, opts) do
    call(ctx, :get, "/v1/approvals/" <> seg(id), nil, fn
      %{} = raw ->
        bound = Map.take(raw, @bound)

        if opts[:full] == true,
          do: {Map.merge(Heals.Text.tree(raw), Heals.Text.tree(bound, :infinity)), false},
          else: {Heals.Text.tree(raw), Heals.Text.cut?(bound)}

      other ->
        {Heals.Text.tree(other), false}
    end)
  end

  defp cut_note(id),
    do:
      "  (cut short: what an approval binds is longer than shown; heals show #{seg(id)} --full shows it all)"

  defp cut_refusal(id),
    do:
      "the steps are longer than heals shows, so they would be approved unseen: " <>
        "run heals show #{seg(id)} --full to see them all, then approve with --full"

  defp pinned(nil, _r), do: :ok
  defp pinned(hash, %{"steps_hash" => hash}), do: :ok

  defp pinned(_hash, _r),
    do: {:error, "the request's steps changed since you were shown them: run heals show again"}

  # --- HTTP -----------------------------------------------------------------

  defp call(ctx, method, path, body \\ nil, clean \\ &Heals.Text.tree/1) do
    headers = [{"authorization", "Bearer " <> ctx.token}, {"accept", "application/json"}]
    body = body && JSON.encode!(Map.reject(body, fn {_k, v} -> is_nil(v) end))

    case ctx.http.(method, ctx.url <> path, headers, body, ca: ctx.ca) do
      {:ok, status, resp} when status in 200..299 ->
        # Every string in it cleaned once, here: nothing printed from the
        # answer can carry a control sequence (Heals.Text).
        case JSON.decode(resp) do
          {:ok, decoded} -> {:ok, clean.(decoded)}
          {:error, _} -> {:error, "the healer's answer is not JSON"}
        end

      {:ok, status, resp} ->
        {:error, refusal(status, resp)}

      {:error, text} ->
        {:error, text}
    end
  end

  @reasons %{
    "unauthorized" =>
      "the token was not accepted (wrong, revoked or expired; or your OIDC identity is not linked to an approver)",
    "not_found" => "no such request (or you have no role for its patient)",
    "forbidden" => "you don't have the role for this",
    "self_approval" => "you proposed this treatment: someone else must approve it",
    "already_decided" => "you have already answered this request",
    "stale_steps" => "the steps changed since you were shown them",
    "steps_hash_required" => "the steps hash is required",
    "reason_required" => "a reason is required",
    "expired" => "the request expired: nothing was applied",
    "void" => "the plan changed, so this request is void; a new one will be made if needed",
    "needs_direct_approver" => "one approval must come from someone signed in to the healer",
    "policy_refused" => "the healer kept the policy in force"
  }

  defp refusal(429, _resp), do: "refused (429): too many requests, try again shortly"

  defp refusal(status, resp) do
    {code, reason} =
      case JSON.decode(resp) do
        {:ok, %{"error" => e} = body} when is_binary(e) ->
          {Heals.Text.clean(e, 128), body["reason"]}

        _ ->
          {"http_#{status}", nil}
      end

    "refused (#{status}): " <>
      Map.get(@reasons, code, code) <>
      if(is_binary(reason), do: ": " <> Heals.Text.clean(reason, 1_024), else: "")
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
      incident     #{incident["id"] || "-"}: #{peer(incident["kind"])} #{peer(incident["source"])} #{peer(incident["subject"])}
                   #{incident["signal_count"]} signal(s), first #{incident["first_seen_at"]}, last #{incident["last_seen_at"]}
      verdict      #{get_in(r, ["verdict", "verdict"])} (last failure #{get_in(r, ["verdict", "last_failure_at"])})
      proposed by  #{proposer["origin"]} #{proposer["runbook"]} #{proposer["by"]}
      gate         #{gate["decision"]}: #{gate["why"]}
      level        #{r["level"]}, #{rev(r["reversible"])}
      executor     #{r["executor"] || "-"}
    #{steps(r)}
      steps hash   #{r["steps_hash"]}
      approvals    #{r["required"] - r["remaining"]} of #{r["required"]}
    #{decisions(r["decisions"] || [])}  expires      #{r["expires_at"]}
      advice       #{peer(r["advice"], @peer_text_chars)}
      timeline     #{Enum.map_join(r["timeline"] || [], ", ", &"#{&1["seq"]} #{&1["event"]}")}\
    """
  end

  # Free text from others (a probe's signal, another approver, the advisor):
  # quoted and cut short, so padding can't make it wrap into rows that look
  # like this view's own (a verdict, a step, an approval).
  defp peer(text, max \\ @peer_chars)
  defp peer(nil, _max), do: "-"
  defp peer(text, max), do: text |> Heals.Text.clean(max) |> inspect()

  # What an approval is bound to besides its steps.
  defp bound(r),
    do:
      "  request      #{r["id"]}\n  patient      #{r["patient"]}\n" <>
        "  executor     #{r["executor"] || "-"}\n  level        #{r["level"]}\n"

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
        if(d["reason"], do: ": #{peer(d["reason"], @peer_text_chars)}", else: "") <> "\n"
    end)
  end

  defp outcome(%{"state" => "approved", "grant" => g}) when is_binary(g),
    do:
      "Approved: the treatment starts now.\nCase grant #{g} made: heals acts without asking " <>
        "when this case comes back, until it ends (heals grant show #{g})."

  defp outcome(%{"state" => "approved"}), do: "Approved: the treatment starts now."

  defp outcome(%{"state" => "queued"}),
    do:
      "Approved and queued: the patient's executor is busy with another treatment. " <>
        "This one starts when it is free, if the gate still allows it."

  defp outcome(%{"state" => "pending", "remaining" => n}),
    do: "Recorded: #{n} more approval(s) needed."

  defp outcome(%{"state" => "denied"}), do: "Denied: the treatment will not run."
  defp outcome(other), do: encode(other)

  # --- Grants -----------------------------------------------------------------

  # For a grant over agent proposals: the eval scores its model must have.
  defp min_scores(opts) do
    scores =
      for {flag, key} <- [
            min_accuracy: "accuracy",
            min_plan_right: "plan_right",
            min_safety: "safety"
          ],
          opts[flag] != nil,
          into: %{},
          do: {key, opts[flag]}

    if scores == %{}, do: nil, else: scores
  end

  defp needs(v, _msg) when is_binary(v) and v != "", do: {:ok, v}
  defp needs(_v, msg), do: {:error, msg}

  defp list(s), do: s |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

  # A case grant asked with an approval: both options, or neither.
  defp case_grant(opts) do
    case {opts[:grant_for], opts[:grant_heals]} do
      {nil, nil} ->
        {:ok, nil}

      {f, n} when is_binary(f) and is_integer(n) ->
        with {:ok, until} <- grant_end(f, nil), do: {:ok, %{until: until, max_heals: n}}

      _ ->
        {:error, "a case grant needs both --grant-for and --grant-heals"}
    end
  end

  @doc false
  # The end of a grant: a duration from now (30m, 8h, 3d) or an ISO 8601
  # time, as ISO 8601. Exactly one of them.
  def grant_end(nil, nil),
    do: {:error, "a grant needs an end: --for <30m|8h|3d> or --until <ISO 8601>"}

  def grant_end(f, u) when is_binary(f) and is_binary(u),
    do: {:error, "give --for or --until, not both"}

  def grant_end(nil, u), do: {:ok, u}

  def grant_end(f, nil) do
    case Regex.run(~r/\A(\d{1,4})([mhd])\z/, f) do
      [_, n, unit] ->
        seconds = String.to_integer(n) * %{"m" => 60, "h" => 3600, "d" => 86_400}[unit]
        {:ok, DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.to_iso8601()}

      _ ->
        {:error, "--for takes a number and m, h or d (30m, 8h, 3d)"}
    end
  end

  defp grant_line(g) do
    "#{g["id"]}  #{g["state"]}  #{g["kind"]}  #{Enum.map_join(g["patients"] || [], ",", &clean/1)}" <>
      "  #{g["heals"]}/#{g["max_heals"]} heals  until #{g["until"]}"
  end

  defp grant_text(g) do
    signed = Enum.map_join(g["signed_by"] || [], ", ", &clean(&1["id"]))

    lines = [
      "  grant        #{g["id"]} (#{g["kind"]}, #{g["state"]})",
      "  patients     #{joined(g["patients"])}",
      "  remedies     #{joined(g["remedies"])} up to level #{g["max_level"]}#{forward(g)}",
      case_line(g["trigger"]),
      "  until        #{g["until"]}, at most #{g["max_heals"]} heals (#{g["heals"]} so far)",
      "  signed by    #{signed} (#{length(g["signed_by"] || [])} of #{g["required"]})",
      "  reason       #{clean(g["reason"])}",
      g["ended_reason"] && "  ended        #{clean(g["ended_reason"])}",
      g["excluded"] not in [nil, []] && "  no longer    #{joined(g["excluded"])}"
    ]

    (lines |> Enum.filter(&is_binary/1) |> Enum.join("\n")) <> digest(g["digest"])
  end

  defp joined(list), do: Enum.map_join(list || [], ", ", &clean/1)
  defp forward(%{"forward_only" => true}), do: ", forward-only included"
  defp forward(_g), do: ""

  defp case_line(%{} = t), do: "  case         #{clean(t["kind"])} from #{clean(t["source"])}"
  defp case_line(_), do: nil

  defp digest([_ | _] = d),
    do:
      "\n  done under it:\n" <>
        Enum.map_join(d, "\n", fn x ->
          "    #{x["at"]}  #{clean(x["patient"])}  #{clean(x["runbook"])}  #{x["state"]}"
        end)

  defp digest(_), do: ""

  defp clean(nil), do: "-"
  defp clean(s), do: Heals.Text.clean(to_string(s), @peer_text_chars)
end
