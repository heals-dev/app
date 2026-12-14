defmodule Heals.Doctor do
  @moduledoc """
  `heals doctor`: checks a running healer and prints one line per check,
  `pass`, `warn`, `fail` or `skip`; any `fail` makes it exit non-zero.

      heals doctor [--url <approvals API>] [--ca <file>] [--token-file <file>]
                   [--ingest-url <url>] [--rpc <command>]
                   [--smoke [--patient <name>]] [--json]

  Through the approvals API (`--url`, `--ca` and the token as every `heals`
  command takes them; `operator.env` from `heals init` sets them):

    * the API answers (`/healthz`);
    * the healer's certificate: the chain verifies against `--ca`, the host
      name matches, it names `spiffe://heals.dev/healer`, and when it
      expires (a warning within 30 days);
    * the token signs in (`/v1/whoami`), which also shows the database
      answers: the healer reads the token's credential from it;
    * the kill switch (on is a warning, not a failure);
    * the HTTP ingest endpoint answers (`--ingest-url`, default the API's
      host on port 7480).

  The rest isn't on any API: with `--rpc`, a command that runs the healer
  release's `rpc` (`docker exec <container> /app/bin/healer rpc`, or
  `/opt/heals/bin/healer rpc` on its host; distributed Erlang listens on
  loopback only), doctor asks the healer itself
  (`Healer.Release.doctor/0`): the database, the intent log's chain (and
  its head, to keep elsewhere), the signing key, the probes linked, the
  policy file loaded at start (`HEALS_POLICY_FILE`: its path, the start of
  its SHA-256, as in the intent log's `policy_loaded` entry, the policy
  key that signed it, and what it sets; `skip` without one), and each listener's TLS. Without `--rpc` those are skipped, saying so.
  `--smoke` (with `--rpc`) runs a real heal of `--patient` (default
  `patient_zero`) that changes nothing (`Healer.Release.smoke_heal/3`,
  `Healer.Healing.Smoke`): the healer's own smoke signal, an incident, the
  built-in `heals/smoke` runbook, a signed `smoke_noop` step applied by a
  linked probe that offers it (the patient's own, with
  `HealProbe.Remedy.SmokeNoop`, else a multi-patient probe that serves the
  patient, such as heal-k8s), verified through the settle window, kept. Each stage is printed with its
  time; at most one per patient every 10 minutes.
  """

  require Record

  @hrl "public_key/include/public_key.hrl"
  Record.defrecordp(:otp_cert, :OTPCertificate, Record.extract(:OTPCertificate, from_lib: @hrl))
  Record.defrecordp(:tbs, :OTPTBSCertificate, Record.extract(:OTPTBSCertificate, from_lib: @hrl))
  Record.defrecordp(:validity, :Validity, Record.extract(:Validity, from_lib: @hrl))
  Record.defrecordp(:extension, :Extension, Record.extract(:Extension, from_lib: @hrl))

  @trust_id "spiffe://heals.dev/healer"
  @warn_days 30
  @patient_re ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/

  @switches [ingest_url: :string, rpc: :string, smoke: :boolean]

  @doc "The switches `heals doctor` takes besides the common ones."
  def switches, do: @switches

  @typedoc """
  `http` (`Heals.HTTP.request/5`'s shape), `tls` (`host, port, ssl options`
  -> `{:ok, peer certificate DER}` or `{:error, reason}`), `cmd` (`program,
  args` -> `{output, exit status}`), `now` (unix seconds).
  """
  @type deps :: map()

  @doc "Runs the checks: `{:ok, text}` if none failed, else `{:error, text}`."
  @spec run(keyword(), map(), deps()) :: {:ok, String.t()} | {:error, String.t()}
  def run(opts, env, deps) do
    deps = Map.merge(%{tls: &peer_cert/3, cmd: &cmd/2}, deps)
    url = String.trim_trailing(opts[:url] || env["HEALS_URL"] || "https://localhost:7490", "/")
    ca = opts[:ca] || env["HEALS_CA"]

    ctx = %{
      url: url,
      ca: ca,
      ingest: String.trim_trailing(opts[:ingest_url] || ingest_url(url), "/"),
      token: token(opts, env),
      deps: deps
    }

    report = report(opts[:rpc], ctx)
    smoke = if opts[:smoke] == true, do: [smoke(opts, ctx)], else: []
    # With --rpc the healer itself says whether its database answers.
    api =
      if opts[:rpc],
        do: Enum.reject(api_checks(ctx), &(&1.name == "database")),
        else: api_checks(ctx)

    checks = api ++ report ++ smoke

    text =
      if opts[:json] == true,
        do:
          JSON.encode!(%{
            "checks" =>
              Enum.map(checks, &Map.new(&1, fn {k, v} -> {to_string(k), to_string(v)} end))
          }),
        else: Enum.map_join(checks, "\n", &line/1)

    if Enum.any?(checks, &(&1.status == :fail)), do: {:error, text}, else: {:ok, text}
  end

  defp line(%{status: s, name: n, detail: d}),
    do: "#{String.pad_trailing(Atom.to_string(s), 4)}  #{String.pad_trailing(n, 13)} #{d}"

  defp check(name, status, detail), do: %{name: name, status: status, detail: detail}

  defp ingest_url(url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h} when is_binary(h) ->
        host = if String.contains?(h, ":"), do: "[#{h}]", else: h
        "#{s}://#{host}:7480"

      _ ->
        url
    end
  end

  defp token(opts, env) do
    case opts[:token_file] || env["HEALS_TOKEN_FILE"] do
      nil ->
        env["HEALS_TOKEN"]

      path ->
        case File.read(path) do
          {:ok, t} -> String.trim(t)
          _ -> nil
        end
    end
  end

  # --- Through the API ------------------------------------------------------

  defp api_checks(ctx) do
    api = healthz("approvals API", ctx.url, ctx)
    cert = certificate(ctx)
    {token, database, kill} = whoami(ctx)
    ingest = healthz("ingest", ctx.ingest, ctx)
    [api, cert, token, database, kill, ingest]
  end

  defp healthz(name, url, ctx) do
    case ctx.deps.http.(:get, url <> "/healthz", [], nil, ca: ctx.ca) do
      {:ok, 200, _} -> check(name, :pass, "#{url} answers")
      {:ok, status, _} -> check(name, :fail, "#{url}/healthz answered #{status}")
      {:error, text} -> check(name, :fail, "#{url}: #{text}")
    end
  end

  defp whoami(%{token: t} = ctx) when is_binary(t) and t != "" do
    headers = [{"authorization", "Bearer " <> t}, {"accept", "application/json"}]

    with {:ok, 200, body} <-
           ctx.deps.http.(:get, ctx.url <> "/v1/whoami", headers, nil, ca: ctx.ca),
         {:ok, %{"id" => id} = me} <- JSON.decode(body) do
      roles = Enum.map_join(me["roles"] || [], " ", &"#{&1["scope"]}=#{&1["role"]}")

      {check(
         "token",
         :pass,
         "signs in as #{Heals.Text.clean(id, 64)} (#{Heals.Text.clean(roles, 160)})"
       ), check("database", :pass, "answers (the healer read the token's credential from it)"),
       kill(me["kill_switch"])}
    else
      other ->
        why =
          case other do
            {:ok, status, _} -> "the approvals API answered #{status}"
            {:error, text} when is_binary(text) -> text
            _ -> "the approvals API's answer is not JSON"
          end

        {check("token", :fail, why),
         check("database", :skip, "unknown: the token didn't sign in"),
         check("kill switch", :skip, "unknown: the token didn't sign in")}
    end
  end

  defp whoami(_ctx) do
    no = "no token: set HEALS_TOKEN_FILE (operator.env from heals init) or --token-file"

    {check("token", :fail, no), check("database", :skip, "unknown without a token"),
     check("kill switch", :skip, "unknown without a token")}
  end

  defp kill(true),
    do: check("kill switch", :warn, "ON: the healer acts on nothing until it is lifted")

  defp kill(_), do: check("kill switch", :pass, "off")

  # The certificate the approvals API presents, over the same TLS the CLI
  # uses (Heals.HTTP: TLS 1.3, the pinned CA, the host name checked).
  defp certificate(ctx) do
    case URI.parse(ctx.url) do
      %URI{scheme: "https", host: host, port: port} ->
        with {:ok, ssl} <- Heals.HTTP.ssl_opts(ctx.url, ctx.ca),
             {:ok, der} <- ctx.deps.tls.(host, port, ssl) do
          describe(der, ctx.deps.now.())
        else
          {:error, why} when is_binary(why) ->
            check("certificate", :fail, why)

          {:error, why} ->
            check("certificate", :fail, "TLS to #{host}:#{port} failed: #{inspect(why)}")
        end

      _ ->
        check("certificate", :skip, "plain http (loopback): no certificate to check")
    end
  end

  defp describe(der, now) do
    otp = :public_key.pkix_decode_cert(der, :otp)
    uris = uris(otp)
    left = div(not_after(otp) - now, 86_400)

    expires =
      "expires #{DateTime.from_unix!(not_after(otp)) |> DateTime.to_date()} (#{left} days)"

    cond do
      @trust_id not in uris ->
        check(
          "certificate",
          :fail,
          "chain and host name verify, but it doesn't name #{@trust_id}; #{expires}"
        )

      left < 0 ->
        check("certificate", :fail, "expired: #{expires}")

      left < @warn_days ->
        check("certificate", :warn, "verifies, names #{@trust_id}; renew soon: #{expires}")

      true ->
        check("certificate", :pass, "verifies, names #{@trust_id}; #{expires}")
    end
  end

  defp uris(cert) do
    exts = cert |> otp_cert(:tbsCertificate) |> tbs(:extensions)
    exts = if is_list(exts), do: exts, else: []

    for extension(extnID: {2, 5, 29, 17}, extnValue: names) <- exts,
        {:uniformResourceIdentifier, uri} <- names,
        do: to_string(uri)
  end

  # Unix seconds of the certificate's notAfter (UTCTime: two-digit years
  # 1950 to 2049, RFC 5280; GeneralizedTime past that).
  defp not_after(cert) do
    case cert |> otp_cert(:tbsCertificate) |> tbs(:validity) |> validity(:notAfter) do
      {:utcTime, t} -> unix(to_string(t), :utc)
      {:generalTime, t} -> unix(to_string(t), :general)
    end
  end

  defp unix(<<yy::binary-2, rest::binary>>, :utc) do
    y = String.to_integer(yy)
    unix("#{if y >= 50, do: 1900 + y, else: 2000 + y}" <> rest, :general)
  end

  defp unix(
         <<y::binary-4, mo::binary-2, d::binary-2, h::binary-2, mi::binary-2, s::binary-2, "Z">>,
         :general
       ) do
    [y, mo, d, h, mi, s] = Enum.map([y, mo, d, h, mi, s], &String.to_integer/1)

    NaiveDateTime.new!(y, mo, d, h, mi, s)
    |> DateTime.from_naive!("Etc/UTC")
    |> DateTime.to_unix()
  end

  @doc false
  # The peer's certificate, once the handshake (and so the chain and host
  # name checks of `ssl`) succeeded.
  def peer_cert(host, port, ssl) do
    case :ssl.connect(to_charlist(host), port, [active: false] ++ ssl, 10_000) do
      {:ok, socket} ->
        result = :ssl.peercert(socket)
        :ssl.close(socket)
        result

      error ->
        error
    end
  end

  # --- Through the release's rpc --------------------------------------------

  defp report(nil, _ctx) do
    why = "not on the approvals API: pass --rpc 'docker exec <container> /app/bin/healer rpc'"

    for name <- ["intent log", "signing key", "probes", "policy", "listeners"],
        do: check(name, :skip, why)
  end

  defp report(rpc, ctx) do
    case rpc_json(rpc, "Healer.Release.doctor()", ctx) do
      {:ok, r} ->
        [
          if(get_in(r, ["database", "ok"]) == true,
            do: check("database", :pass, "answers (asked inside the healer)"),
            else:
              check(
                "database",
                :fail,
                "doesn't answer: #{inspect(get_in(r, ["database", "error"]))}"
              )
          ),
          intent_log(r["intent_log"] || %{}),
          if(r["signing_key"] == true,
            do: check("signing key", :pass, "loaded: the healer can sign treatment steps"),
            else:
              check(
                "signing key",
                :fail,
                "none: every treatment is denied (no_signing_key); set HEALS_SIGNING_KEY"
              )
          ),
          probes(r["probes"] || []),
          policy(r),
          listeners(r["listeners"] || %{})
        ]

      {:error, why} ->
        [check("rpc", :fail, why)]
    end
  end

  defp intent_log(%{"ok" => true, "seq" => seq, "head" => head}),
    do:
      check(
        "intent log",
        :pass,
        "the chain verifies; head seq=#{seq} hash=#{head} (keep it elsewhere)"
      )

  defp intent_log(other),
    do: check("intent log", :fail, "the chain doesn't verify: #{inspect(other["error"])}")

  defp probes([]), do: check("probes", :warn, "none linked")

  defp probes(list) do
    linked =
      list
      |> Enum.map(
        &"#{Heals.Text.clean(to_string(&1["patient"]), 64)} (#{Heals.Text.clean(to_string(&1["kind"]), 16)})"
      )
      |> Enum.uniq()
      |> Enum.sort()

    check("probes", :pass, "#{length(list)} linked: #{Enum.join(linked, ", ")}")
  end

  # The policy file the healer loaded at start (HEALS_POLICY_FILE): its
  # path, the start of its SHA-256 (the intent log's policy_loaded entry
  # has it whole), and what it sets.
  defp policy(%{"policy" => %{} = p}) do
    sha = p["sha256"] |> to_string() |> Heals.Text.clean(64) |> String.slice(0, 12)

    sets =
      [
        count(p["runbooks"], "runbook"),
        count(p["security_signals"], "security rule"),
        count(p["modes"], "mode"),
        is_integer(p["quiet_after_ms"]) && "quiet after #{duration(p["quiet_after_ms"])}"
      ]
      |> Enum.filter(&is_binary/1)

    kept =
      [
        {"runbooks", "runbooks"},
        {"security_signals", "security rules"},
        {"modes", "modes"},
        {"quiet_after_ms", "quiet period"}
      ]
      |> Enum.filter(fn {k, _} -> p[k] == nil end)
      |> Enum.map(&elem(&1, 1))

    text =
      Enum.join(sets, ", ") <>
        if(kept == [],
          do: "",
          else: "#{if sets == [], do: "", else: "; "}compiled-in " <> Enum.join(kept, ", ")
        )

    check(
      "policy",
      :pass,
      "#{Heals.Text.clean(to_string(p["file"]), 200)} sha256:#{sha} signed by " <>
        "#{Heals.Policy.short(p["signed_by"])}: #{text}"
    )
  end

  defp policy(%{"policy" => nil}),
    do:
      check(
        "policy",
        :skip,
        "no policy file (HEALS_POLICY_FILE unset): the image's compiled-in runbooks, rules and modes"
      )

  defp policy(_r),
    do: check("policy", :skip, "this healer doesn't report its policy file (older than this CLI)")

  defp count(n, one) when is_integer(n), do: "#{n} #{one}#{if n == 1, do: "", else: "s"}"
  defp count(_n, _one), do: nil

  defp listeners(map) do
    text =
      map
      |> Enum.sort()
      |> Enum.map_join(", ", fn {name, l} ->
        "#{name} #{l["ip"]}:#{l["port"]} #{if l["tls"], do: "tls", else: "plaintext"}"
      end)

    plain_open =
      Enum.filter(map, fn {_n, l} ->
        l["tls"] != true and not Heals.HTTP.loopback?(to_string(l["ip"]))
      end)

    if plain_open == [],
      do: check("listeners", :pass, text),
      else: check("listeners", :fail, text <> " (plaintext off loopback)")
  end

  defp smoke(opts, ctx) do
    patient = opts[:patient] || "patient_zero"

    cond do
      opts[:rpc] == nil ->
        check("smoke", :skip, "needs --rpc: the smoke heal is started inside the healer")

      not Regex.match?(@patient_re, patient) ->
        check("smoke", :fail, "--patient #{inspect(patient)} is not a patient name")

      true ->
        expr = "Healer.Release.smoke_heal(#{inspect(patient)})"
        opts[:rpc] |> rpc_json(expr, ctx) |> smoke_check(patient)
    end
  end

  defp smoke_check({:ok, %{"ok" => true} = r}, patient),
    do: check("smoke", :pass, "#{patient}: a no-op heal, kept; #{stages(r)}")

  defp smoke_check({:ok, %{"error" => "no probe of " <> _}}, patient),
    do: check("smoke", :skip, "#{patient} has no probe linked")

  # The healer allows one smoke heal per patient per interval: not run now,
  # which is a skip that says why, not a failure.
  defp smoke_check({:ok, %{"error" => "a smoke heal of " <> _ = why}}, _patient),
    do: check("smoke", :skip, "not run: " <> Heals.Text.clean(why, 200))

  defp smoke_check({:ok, r}, patient) do
    why = r["error"] || "ended #{r["state"]}: #{r["reason"]}"
    stages = if r["stages"] in [nil, []], do: "", else: "; #{stages(r)}"
    check("smoke", :fail, "#{patient}: #{Heals.Text.clean(to_string(why), 200)}#{stages}")
  end

  defp smoke_check({:error, why}, _patient), do: check("smoke", :fail, why)

  # "signal 0 ms, proposed 40 ms, ..., kept 30.2 s"
  defp stages(r) do
    r["stages"]
    |> List.wrap()
    |> Enum.take(16)
    |> Enum.map_join(", ", fn s ->
      "#{Heals.Text.clean(to_string(s["stage"]), 32)} #{duration(s["ms"])}"
    end)
  end

  defp duration(ms) when is_integer(ms) and ms >= 10_000, do: "#{Float.round(ms / 1000, 1)} s"
  defp duration(ms) when is_integer(ms), do: "#{ms} ms"
  defp duration(_), do: "?"

  # Runs `<rpc> <expression>` and reads the last line it printed as JSON.
  defp rpc_json(rpc, expr, ctx) do
    case OptionParser.split(rpc) do
      [program | args] -> program |> ctx.deps.cmd.(args ++ [expr]) |> rpc_answer()
      [] -> {:error, "--rpc is empty"}
    end
  end

  defp rpc_answer({out, 0}) do
    last = out |> String.split("\n", trim: true) |> List.last()

    case last && JSON.decode(last) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, "the healer's rpc printed no JSON: #{Heals.Text.clean(out, 160)}"}
    end
  end

  defp rpc_answer({out, status}),
    do: {:error, "--rpc failed (#{status}): #{Heals.Text.clean(out, 160)}"}

  defp cmd(program, args) do
    case System.find_executable(program) do
      nil -> {"#{program}: not found", 127}
      path -> System.cmd(path, args, stderr_to_stdout: true)
    end
  end
end
