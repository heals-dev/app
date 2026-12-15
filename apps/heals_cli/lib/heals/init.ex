defmodule Heals.Init do
  @moduledoc """
  `heals init`: everything a healer needs to start, in one folder.

      heals init [--out <dir>] [--name <dns-or-ip> ...] [--patient <name> ...]
                 [--k8s] [--sender <name>[:<patients>] ...]
                 [--approver <id>[:<scope>=<role>,...] ...]
                 [--alg p384|mldsa87] [--listen <ip>] [--config-dir <path>]
                 [--bundled-db | --database-url <url> [--db-ca <path>]]
                 [--operator-url <url>] [--k8s-namespace <ns> [--k8s-service <name>]
                 [--k8s-patient <name>:<namespace>[,<namespace>...] ...]]
                 [--days <n>] [--ca-days <n>] [--key-id <id>]
                 [--yes] [--plan] [--json]

  It writes, under `--out` (default `./heals`, every folder 0700):

    * `ca/`: the CA (`ca.crt`, `ca.key`). The CA key stays here: nothing
      else needs it but a later `heals init` adding certificates.
    * `healer/`, the folder the healer mounts (read-only, at `--config-dir`,
      default `/etc/heals`): `tls/healer.crt` and `.key` for the `--name`s
      (DNS names and IP addresses, default `localhost`, `127.0.0.1` and
      `healer`) with the URI SAN `spiffe://heals.dev/healer`, `tls/ca.crt`,
      the ML-DSA-87 step-signing key `keys/healer.key.json`
      (`HealProtocol.Keys`' format), and `approvers.json`: the approvers'
      personal tokens as the healer stores them (PBKDF2-HMAC-SHA-384,
      210,000 iterations, a 16-byte salt), which the healer's container
      imports at start for approvers it doesn't have yet
      (`HEALS_APPROVERS_FILE`). No token itself is in it. And
      `policy.json`, the healing policy the healer reads at start
      (`HEALS_POLICY_FILE`, `Healer.Healing.PolicyFile`): written once,
      valid and empty (no runbooks, security rules or per-patient modes),
      and never again, so the operator's edits stay; 0644, it holds no
      secret. With it `policy.pub.json`, the policy public key the healer
      pins (`HEALS_POLICY_PUBKEY`), and `policy.json.sig`, the starter's
      signature: `heals init` signs only a policy it writes, never one
      that exists (`heals policy sign` is the operator's act), and says
      whether the signature verifies.
    * `ca/policy.key.json`: the operator's policy key (ML-DSA-87,
      `Heals.Policy`), made once, kept with the CA key, never given to the
      healer.
    * `probes/`: a certificate and key per `--patient`
      (`spiffe://heals.dev/patient/<name>`) and, with `--k8s`, heal-k8s's
      (`spiffe://heals.dev/probe/k8s`), with `ca.crt` and `healer.pub.json`,
      the signing key's public half that probes pin.
    * `keys/intent_log.key`: the intent log's chain key (32 random bytes,
      hex) and `tokens/ingest/<sender>.token`, an HTTP ingest token per
      `--sender` for the patients after its `:` (default any; without
      `--sender`, one named `default`: the healer needs a token to serve
      ingest off loopback); both go into `healer.env`.
    * `tokens/approvers/<id>.token`: a personal token per `--approver`
      (default `admin`, with `*=approve,*=deny,*=lift_freeze,*=kill_switch,*=policy_reload`).
    * `healer.env`: the healer's environment (`docker run --env-file`, or a
      systemd `EnvironmentFile`; not shell syntax).
    * `operator.env`: `HEALS_URL`, `HEALS_CA` and `HEALS_TOKEN_FILE` for the
      `heals` CLI on this machine (`heals doctor`). Its paths are absolute,
      and every run writes them for the folder's current place: after
      moving or copying the folder, run `heals init` again in it. The CLI
      says so when the CA or token file it names is missing.
    * `heals-init.json`: what was asked for, so running `heals init` again
      in the same folder adds patients, senders and approvers.

  Certificates are P-384 with SHA-384 by default, or ML-DSA-87 (`--alg
  mldsa87`, OpenSSL 3.5 or later), made with `openssl` exactly as
  `tools/dev/certs.sh` makes them; the healer serves TLS 1.3 only.

  Every file that holds a secret (keys, tokens, `healer.env`,
  `approvers.json`, `heals-init.json`) is mode 0600, made in an owner-only
  folder before it is renamed into place, so no one else can open it, even
  for a moment. A file that exists is kept, never overwritten:
  `healer.env`, `operator.env`, `approvers.json` and the CA certificate's
  copies are made again from what the folder holds, and written only if
  they changed. A file whose bytes and mode would stay the same is left as
  it is (same inode, same mtime), so a container that bind-mounts it keeps
  seeing it. `approvers.json` keeps an approver's salt and hash while they
  still match its token, its roles and its name: run again with the same
  approvers and tokens, it is not written.

  Its `Next:` lines say how to start the healer. With `--k8s-namespace`:
  `kubectl apply` of `k8s/`, a `kubectl create namespace` per patient
  namespace, and the `helm install` line of the chart at this CLI's own
  version (`--version`, so a release candidate resolves), the images by
  that version's tag (pin their digests instead: the chart README's
  step 1), the database chosen here, and `healK8s.patients` from
  `--k8s-patient` (heal-k8s's patients and the namespaces it watches for
  each; it implies `--k8s`). Otherwise the `docker compose` line to run in
  the Compose folder (`deploy/compose`, or a copy of it).

  The starter policy has no runbooks. A runbook's source is exact, or left
  out to match every source (`pod/<name>` too), so none can cover every
  deployment of a patient: per `--k8s-patient`, the output prints a
  runbook to fill in with a deployment name (a heal-k8s crash, treated with
  `rollback_rollout`, which returns only to a revision heal-k8s marked
  known-good), and `--json` gives it as `k8s_runbook_examples`.

  Without `--yes`, on a terminal, it asks for what the flags didn't say and
  shows the plan before writing. `--plan` only prints what it would create,
  keep and update (`--json` as JSON, for agents and review), and writes
  nothing.
  """

  alias Heals.Init.K8s

  @trust "spiffe://heals.dev"
  @default_names ["localhost", "127.0.0.1", "healer"]
  @operator_url "https://localhost:7490"
  @gitignore "# heals init: keys, tokens and passwords. Never commit.\n*\n"
  @default_approver_roles [
    "*=approve",
    "*=deny",
    "*=lift_freeze",
    "*=kill_switch",
    "*=policy_reload"
  ]
  @iterations 210_000
  # The starter healer/policy.json (Healer.Healing.PolicyFile): no
  # runbooks (so the image's sample ones don't apply), no security rules,
  # no per-patient modes; the quiet period stays the healer's default.
  @starter_policy ~s({\n  "runbooks": [],\n  "security_signals": [],\n  "modes": {}\n}\n)
  @version 1
  # This CLI's release (HEALS_VERSION when it was built, mix.exs): the
  # chart and image version its Next: lines name.
  @cli_version Mix.Project.config()[:version]

  @name_re ~r/\A(?=.{1,253}\z)[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*\z/
  @patient_re ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/
  @sender_re ~r/\A[a-z0-9][a-z0-9._-]{0,31}\z/
  @approver_re ~r/\A[a-z0-9][a-z0-9._@-]{0,63}\z/
  @scope_re ~r/\A[A-Za-z0-9._:\/@*-]{1,128}\z/
  @roles ~w(approve deny lift_freeze kill_switch policy_reload)

  @switches [
    out: :string,
    name: :keep,
    patient: :keep,
    k8s: :boolean,
    sender: :keep,
    approver: :keep,
    alg: :string,
    listen: :string,
    config_dir: :string,
    database_url: :string,
    db_ca: :string,
    bundled_db: :boolean,
    operator_url: :string,
    k8s_namespace: :string,
    k8s_service: :string,
    k8s_patient: :keep,
    days: :integer,
    ca_days: :integer,
    key_id: :string,
    yes: :boolean,
    plan: :boolean,
    json: :boolean
  ]

  @doc "The switches `heals init` takes."
  def switches, do: @switches

  @typedoc """
  `openssl` (args -> `{output, exit status}`), `rand` (n -> bytes),
  `ask` (a prompt -> the line typed, or `:eof`), `terminal?`.
  """
  @type deps :: map()

  @doc "Runs `heals init` with parsed options: `{:ok, text}` or `{:error, text}`."
  @spec run(keyword(), deps()) :: {:ok, String.t()} | {:error, String.t()}
  def run(opts, deps) do
    deps = Map.merge(default_deps(), deps)
    out = Path.expand(opts[:out] || "heals")

    interactive? =
      deps.terminal? and opts[:yes] != true and opts[:plan] != true and opts[:json] != true

    with :ok <- access(out, opts[:plan] != true),
         {:ok, saved} <- read_manifest(out),
         saved = saved || %{},
         {:ok, wanted} <- if(interactive?, do: ask(opts, saved, deps), else: {:ok, opts}),
         {:ok, m} <- manifest(wanted, saved),
         plan = plan(out, m),
         :ok <- check_plan(plan, out) do
      output(opts, interactive?, out, m, plan, deps)
    end
  end

  defp output(opts, interactive?, out, m, plan, deps) do
    cond do
      opts[:plan] == true and opts[:json] == true ->
        {:ok, JSON.encode!(plan_json(out, m, plan))}

      opts[:plan] == true ->
        {:ok, plan_text(out, m, plan)}

      interactive? and not confirmed?(out, m, plan, deps) ->
        {:error, "nothing written"}

      true ->
        write(out, m, plan, deps, opts[:json] == true)
    end
  end

  defp default_deps do
    %{
      openssl: fn args -> System.cmd("openssl", args, stderr_to_stdout: true) end,
      rand: &:crypto.strong_rand_bytes/1,
      ask: fn prompt -> IO.gets(prompt) end,
      terminal?: :io.getopts(:standard_io)[:terminal] == true
    }
  end

  # --- What is asked for ----------------------------------------------------

  defp read_manifest(out) do
    path = Path.join(out, "heals-init.json")

    case File.read(path) do
      {:ok, body} ->
        case JSON.decode(body) do
          {:ok, %{"version" => @version} = m} -> {:ok, m}
          _ -> {:error, "#{path} is not a heals init manifest (version #{@version})"}
        end

      {:error, :enoent} ->
        {:ok, nil}

      {:error, :eacces} ->
        {:error, denied(path, "read")}

      {:error, why} ->
        {:error, "can't read #{path}: #{:file.format_error(why)}"}
    end
  end

  # Before anything else: the folder (or the nearest folder above it that
  # exists, where it would be made) must be ours to read and, unless only
  # the plan is asked for, to write. In the healer image run as its own
  # user (10001) on a folder the operator owns, it isn't: say so once,
  # with the fix, before any file is touched.
  defp access(out, write?) do
    dir = existing(out)

    case File.stat(dir) do
      {:ok, %{access: :read_write}} -> :ok
      {:ok, %{access: :read}} when not write? -> :ok
      {:ok, _} -> {:error, denied(dir, if(write?, do: "read and write", else: "read"))}
      {:error, :eacces} -> {:error, denied(dir, "read")}
      {:error, _} -> :ok
    end
  end

  defp existing(dir) do
    parent = Path.dirname(dir)

    case File.lstat(dir) do
      {:error, :enoent} when parent != dir -> existing(parent)
      _ -> dir
    end
  end

  defp denied(path, what),
    do:
      "heals init can't #{what} #{path}: permission denied. In the healer image, " <>
        "run the container as your own user: docker run --user \"$(id -u):$(id -g)\" ..."

  # Prompts for what the flags left out, on a terminal. An empty answer
  # keeps the value shown in brackets.
  defp ask(opts, saved, deps) do
    names = Keyword.get_values(opts, :name)
    names = if names == [], do: saved["names"] || @default_names, else: names
    patients = Keyword.get_values(opts, :patient)
    patients = if patients == [], do: saved["patients"] || [], else: patients

    with {:ok, names} <-
           prompt(deps, "Healer DNS names and IP addresses", Enum.join(names, ",")),
         {:ok, patients} <-
           prompt(deps, "Patients (one certificate each)", Enum.join(patients, ",")),
         {:ok, k8s} <-
           prompt(
             deps,
             "A certificate for heal-k8s (y/n)",
             yes_no(opts[:k8s] || saved["k8s"])
           ),
         {:ok, senders} <-
           prompt(
             deps,
             "Ingest senders, name[:patients] separated by spaces",
             Enum.join(Keyword.get_values(opts, :sender), " ")
           ),
         {:ok, approvers} <-
           prompt(
             deps,
             "Approvers, id[:scope=role,...] separated by spaces",
             Enum.join(Keyword.get_values(opts, :approver), " ")
           ) do
      split = fn text, sep ->
        text
        |> String.split(sep, trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
      end

      {:ok,
       Keyword.drop(opts, [:name, :patient, :k8s, :sender, :approver]) ++
         Enum.map(split.(names, ","), &{:name, &1}) ++
         Enum.map(split.(patients, ","), &{:patient, &1}) ++
         [k8s: String.downcase(k8s) in ["y", "yes"]] ++
         Enum.map(split.(senders, " "), &{:sender, &1}) ++
         Enum.map(split.(approvers, " "), &{:approver, &1})}
    end
  end

  defp yes_no(true), do: "y"
  defp yes_no(_), do: "n"

  defp prompt(deps, question, default) do
    case deps.ask.("#{question} [#{default}]: ") do
      line when is_binary(line) ->
        case String.trim(line) do
          "" -> {:ok, default}
          text -> {:ok, text}
        end

      _ ->
        {:error, "nothing written: no answer"}
    end
  end

  defp confirmed?(out, m, plan, deps) do
    IO.puts(:stderr, plan_text(out, m, plan))

    case deps.ask.("Write these files? [y/N] ") do
      line when is_binary(line) -> String.downcase(String.trim(line)) in ["y", "yes"]
      _ -> false
    end
  end

  # The manifest: what was saved, with what the flags add. Names, the
  # algorithm and the paths are replaced when given; patients, senders and
  # approvers are added to.
  defp manifest(opts, saved) do
    names = Keyword.get_values(opts, :name)
    pick = fn key, default -> opts[key] || saved[Atom.to_string(key)] || default end

    with {:ok, alg} <- alg(pick.(:alg, "p384")),
         {:ok, names} <- names(if(names == [], do: pick.(:names, @default_names), else: names)),
         {:ok, patients} <- patients(Keyword.get_values(opts, :patient)),
         {:ok, senders} <- senders(Keyword.get_values(opts, :sender)),
         {:ok, approvers} <- approvers(Keyword.get_values(opts, :approver)),
         {:ok, k8s_patients} <- k8s_patients(Keyword.get_values(opts, :k8s_patient)),
         {:ok, listen} <- ip(pick.(:listen, "0.0.0.0")),
         {:ok, days} <- days(pick.(:days, 365), "--days"),
         {:ok, ca_days} <- days(pick.(:ca_days, 3650), "--ca-days"),
         {:ok, config_dir} <- config_dir(pick.(:config_dir, "/etc/heals")),
         {:ok, key_id} <- key_id(pick.(:key_id, "healer")),
         {:ok, database} <- database(opts, saved),
         {:ok, operator_url, operator_host} <- operator_url(pick.(:operator_url, @operator_url)),
         {:ok, cluster} <-
           cluster(pick.(:k8s_namespace, nil), pick.(:k8s_service, "heals-healer")) do
      approvers = with_admin(Map.merge(pick.(:approvers, %{}), approvers))
      k8s_patients = Map.merge(pick.(:k8s_patients, %{}), k8s_patients)
      # The names heals doctor and the cluster reach the healer by.
      names = Enum.uniq(names ++ [operator_host | cluster.names])

      {:ok,
       %{
         "version" => @version,
         "alg" => alg,
         "names" => names,
         "patients" => Enum.uniq(pick.(:patients, []) ++ patients),
         "k8s" => opts[:k8s] == true or saved["k8s"] == true or k8s_patients != %{},
         "k8s_patients" => k8s_patients,
         "senders" => with_sender(Map.merge(pick.(:senders, %{}), senders)),
         "approvers" => approvers,
         "listen" => listen,
         "days" => days,
         "ca_days" => ca_days,
         "config_dir" => config_dir,
         "key_id" => key_id,
         "database" => database,
         "database_url" => if(database == "external", do: pick.(:database_url, nil)),
         "db_ca" => if(database == "external", do: pick.(:db_ca, nil)),
         "operator_url" => operator_url,
         "k8s_namespace" => cluster.namespace,
         "k8s_service" => cluster.service
       }}
    end
  end

  # The bundled Postgres (a password made here) unless an external one is
  # given; once chosen, kept until the other is asked for.
  defp database(opts, saved) do
    external? = opts[:database_url] != nil or opts[:db_ca] != nil

    case {opts[:bundled_db] == true, external?} do
      {true, true} -> {:error, "--bundled-db or --database-url/--db-ca, not both"}
      {true, false} -> {:ok, "bundled"}
      {false, false} -> {:ok, saved["database"] || "bundled"}
      {false, true} -> external(opts, saved)
    end
  end

  defp external(opts, saved) do
    if opts[:database_url] || saved["database"] == "external",
      do: {:ok, "external"},
      else: {:error, "--db-ca is for an external database: give --database-url too"}
  end

  # heals doctor's URL for the approvals API, which Compose and the chart
  # don't publish: by default the API on this machine (a port published to
  # loopback, or kubectl port-forward). Its host goes into the healer's
  # certificate.
  defp operator_url(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, port: port, path: path, query: nil, userinfo: nil}
      when is_binary(host) and host != "" and path in [nil, "", "/"] ->
        host = host |> String.trim_leading("[") |> String.trim_trailing("]")

        if ip?(host) or Regex.match?(@name_re, host),
          do: {:ok, "https://#{bracket(host)}:#{port}", host},
          else:
            {:error, "--operator-url: #{inspect(host)} is neither a DNS name nor an IP address"}

      _ ->
        {:error, "--operator-url must be https://host[:port]"}
    end
  end

  defp bracket(host), do: if(String.contains?(host, ":"), do: "[#{host}]", else: host)

  # --k8s-namespace: the Service's in-cluster names go into the healer's
  # certificate, and k8s/ holds the chart's Secrets.
  defp cluster(nil, _service), do: {:ok, %{namespace: nil, service: nil, names: []}}

  defp cluster(ns, service) do
    label = ~r/\A[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\z/

    cond do
      not Regex.match?(label, ns) ->
        {:error, "--k8s-namespace #{inspect(ns)}: a DNS label (a-z, 0-9, '-', at most 63)"}

      not Regex.match?(label, service) ->
        {:error, "--k8s-service #{inspect(service)}: a DNS label (a-z, 0-9, '-', at most 63)"}

      true ->
        {:ok,
         %{
           namespace: ns,
           service: service,
           names: ["#{service}.#{ns}.svc", "#{service}.#{ns}.svc.cluster.local"]
         }}
    end
  end

  # The healer refuses HTTP ingest off loopback without a token: one sender,
  # "default", for any patient, unless some are asked for.
  defp with_sender(senders) when senders == %{}, do: %{"default" => ["*"]}
  defp with_sender(senders), do: senders

  defp with_admin(approvers) when approvers == %{}, do: %{"admin" => @default_approver_roles}
  defp with_admin(approvers), do: approvers

  defp alg(a) when a in ["p384", "mldsa87"], do: {:ok, a}
  defp alg(a), do: {:error, "--alg must be p384 or mldsa87, not #{inspect(a)}"}

  defp names([]), do: {:error, "the healer needs at least one --name"}

  defp names(list) do
    case Enum.find(list, &(not (ip?(&1) or Regex.match?(@name_re, &1)))) do
      nil -> {:ok, Enum.uniq(list)}
      bad -> {:error, "--name #{inspect(bad)} is neither a DNS name nor an IP address"}
    end
  end

  defp patients(list) do
    case Enum.find(list, &(not Regex.match?(@patient_re, &1))) do
      nil -> {:ok, list}
      bad -> {:error, "--patient #{inspect(bad)}: letters, digits, '.', '_' and '-', at most 63"}
    end
  end

  # name or name:patient,patient
  defp senders(list) do
    Enum.reduce_while(list, {:ok, %{}}, fn entry, {:ok, acc} ->
      {name, patients} =
        case String.split(entry, ":", parts: 2) do
          [name] -> {name, ["*"]}
          [name, patients] -> {name, String.split(patients, ",", trim: true)}
        end

      cond do
        not Regex.match?(@sender_re, name) ->
          {:halt, {:error, "--sender #{inspect(name)}: a-z, 0-9, '.', '_' and '-', at most 32"}}

        patients == [] or not Enum.all?(patients, &(&1 == "*" or Regex.match?(@patient_re, &1))) ->
          {:halt, {:error, "--sender #{name}: patients are names separated by commas, or *"}}

        true ->
          {:cont, {:ok, Map.put(acc, name, if("*" in patients, do: ["*"], else: patients))}}
      end
    end)
  end

  # name:namespace,namespace: heal-k8s's patients, for the chart.
  defp k8s_patients(list) do
    label = ~r/\A[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\z/

    Enum.reduce_while(list, {:ok, %{}}, fn entry, {:ok, acc} ->
      {name, nss} =
        case String.split(entry, ":", parts: 2) do
          [name] -> {name, []}
          [name, nss] -> {name, String.split(nss, ",", trim: true)}
        end

      cond do
        not Regex.match?(@patient_re, name) ->
          {:halt,
           {:error,
            "--k8s-patient #{inspect(name)}: letters, digits, '.', '_' and '-', at most 63"}}

        nss == [] or not Enum.all?(nss, &Regex.match?(label, &1)) ->
          {:halt,
           {:error, "--k8s-patient #{name}: namespaces after ':', DNS labels separated by commas"}}

        true ->
          {:cont, {:ok, Map.put(acc, name, Enum.uniq(nss))}}
      end
    end)
  end

  # id or id:scope=role,scope=role
  defp approvers(list) do
    Enum.reduce_while(list, {:ok, %{}}, fn entry, {:ok, acc} ->
      {id, roles} =
        case String.split(entry, ":", parts: 2) do
          [id] -> {id, @default_approver_roles}
          [id, roles] -> {id, String.split(roles, ",", trim: true)}
        end

      cond do
        not Regex.match?(@approver_re, id) or id == "heals" ->
          {:halt,
           {:error,
            "--approver #{inspect(id)}: a-z, 0-9, '.', '_', '@' and '-', at most 64 (not heals)"}}

        roles == [] or not Enum.all?(roles, &role?/1) ->
          {:halt,
           {:error, "--approver #{id}: roles are scope=role (role: #{Enum.join(@roles, ", ")})"}}

        true ->
          {:cont, {:ok, Map.put(acc, id, Enum.uniq(roles))}}
      end
    end)
  end

  defp role?(text) do
    case String.split(text, "=") do
      [scope, role] ->
        Regex.match?(@scope_re, scope) and role in @roles and
          (scope == "*" or role not in ["kill_switch", "policy_reload"])

      _ ->
        false
    end
  end

  defp ip(text) do
    if ip?(text), do: {:ok, text}, else: {:error, "--listen must be an IP address"}
  end

  defp ip?(text), do: match?({:ok, _}, :inet.parse_strict_address(to_charlist(text)))

  defp days(n, _flag) when is_integer(n) and n >= 1 and n <= 36_500, do: {:ok, n}
  defp days(_n, flag), do: {:error, "#{flag} must be 1 to 36500"}

  defp config_dir("/" <> _ = dir), do: {:ok, String.trim_trailing(dir, "/")}
  defp config_dir(_dir), do: {:error, "--config-dir must be an absolute path"}

  defp key_id(id) do
    if Regex.match?(~r/\A[A-Za-z0-9._-]{1,64}\z/, id),
      do: {:ok, id},
      else: {:error, "--key-id: letters, digits, '.', '_' and '-', at most 64"}
  end

  # --- The plan -------------------------------------------------------------

  # Every file, what it is, whether it holds a secret, and whether it would
  # be created, kept (it exists) or updated (written again from the rest).
  defp plan(out, m) do
    alg = if m["alg"] == "p384", do: "P-384", else: "ML-DSA-87"

    certs =
      [
        {"ca/ca", "the CA (#{alg}, #{m["ca_days"]} days)"},
        {"healer/tls/healer", "the healer: #{Enum.join(m["names"], ", ")}, #{@trust}/healer"}
      ] ++
        Enum.map(
          m["patients"],
          &{"probes/patient-#{&1}", "patient #{&1}: #{@trust}/patient/#{&1}"}
        ) ++
        if(m["k8s"], do: [{"probes/probe-k8s", "heal-k8s: #{@trust}/probe/k8s"}], else: [])

    files =
      Enum.flat_map(certs, fn {base, about} ->
        [{base <> ".key", true, about <> ": private key"}, {base <> ".crt", false, about}]
      end) ++
        [
          {"healer/keys/healer.key.json", true, "the healer's step-signing key (ML-DSA-87)"},
          {"probes/healer.pub.json", false, "its public half, for probes to pin"},
          {"keys/intent_log.key", true, "the intent log's chain key (in healer.env)"},
          {"ca/policy.key.json", true,
           "the policy signing key (ML-DSA-87): signs healer/policy.json, never given to the healer"},
          {"healer/policy.pub.json", false, "its public half, which the healer pins"},
          {"healer/policy.json", false,
           "the healing policy: runbooks, security rules, modes (yours to edit)"}
        ] ++
        Enum.map(m["senders"], fn {s, p} ->
          {"tokens/ingest/#{s}.token", true,
           "ingest token for #{s} (patients #{Enum.join(p, ",")})"}
        end) ++
        Enum.map(m["approvers"], fn {id, roles} ->
          {"tokens/approvers/#{id}.token", true,
           "personal token of approver #{id} (#{Enum.join(roles, " ")})"}
        end) ++
        if(m["database"] == "bundled",
          do: [{"db/password", true, "the bundled Postgres' password (in DATABASE_URL)"}],
          else: []
        )

    k8s =
      if m["k8s_namespace"],
        do: Enum.map(K8s.files(m), fn {f, about} -> {"k8s/" <> f, true, about} end),
        else: []

    derived =
      [
        {".gitignore", false, "keeps this folder out of any git repository"},
        {"healer/tls/ca.crt", false, "the CA certificate, for the healer"},
        {"probes/ca.crt", false, "the CA certificate, for probes"},
        {"healer/approvers.json", true,
         "the approvers' tokens as the healer stores them (hashed)"},
        {"healer.env", true, "the healer's environment"},
        {"operator.env", false, "the heals CLI's environment on this machine"},
        {"heals-init.json", true, "what heals init was asked for"}
      ] ++ k8s

    files =
      Enum.map(files, fn {path, secret, about} ->
        %{
          path: path,
          secret: secret,
          about: about,
          action: if(File.exists?(Path.join(out, path)), do: "keep", else: "create")
        }
      end)

    files ++
      [sig_plan(out, Enum.find(files, &(&1.path == "healer/policy.json")).action)] ++
      Enum.map(derived, fn {path, secret, about} ->
        %{
          path: path,
          secret: secret,
          about: about,
          action: if(File.exists?(Path.join(out, path)), do: "update", else: "create")
        }
      end)
  end

  # healer/policy.json.sig: made only with a policy made now; an existing
  # policy is never signed here (signing is the operator's act: heals
  # policy sign), only its state shown.
  defp sig_plan(_out, "create"),
    do: %{
      path: "healer/policy.json.sig",
      secret: false,
      about: "the starter policy's signature, by ca/policy.key.json",
      action: "create"
    }

  defp sig_plan(out, "keep") do
    {action, about} =
      case policy_signature(out) do
        :verifies ->
          {"keep", "the policy's signature: verifies"}

        :missing ->
          {"none", "MISSING: the healer refuses the policy: " <> sign_hint(out)}

        {:invalid, why} ->
          {"keep", "DOESN'T VERIFY (#{why}): the healer refuses the policy: " <> sign_hint(out)}
      end

    %{path: "healer/policy.json.sig", secret: false, about: about, action: action}
  end

  defp sign_hint(out),
    do:
      "heals policy sign --key #{Path.join(out, "ca/policy.key.json")} " <>
        Path.join(out, "healer/policy.json")

  # Whether healer/policy.json.sig is a valid signature of healer/policy.json
  # by healer/policy.pub.json, as the healer will decide.
  defp policy_signature(out) do
    dir = Path.join(out, "healer")
    sig = Path.join(dir, "policy.json.sig")

    with true <- File.exists?(sig) || :missing,
         {:ok, key} <- Heals.Policy.read_key(Path.join(dir, "policy.pub.json"), :public),
         {:ok, bytes} <- File.read(Path.join(dir, "policy.json")),
         {:ok, sig} <- File.read(sig),
         :ok <- Heals.Policy.check(bytes, sig, key) do
      :verifies
    else
      :missing -> :missing
      {:error, why} when is_binary(why) -> {:invalid, why}
      {:error, why} -> {:invalid, :file.format_error(why) |> to_string()}
    end
  end

  # A certificate without its key (or the other way round) can't be kept
  # or made again without throwing the other away: the person decides.
  defp check_plan(plan, out) do
    by_path = Map.new(plan, &{&1.path, &1.action})

    half =
      Enum.find(plan, fn %{path: p} ->
        key = String.replace_suffix(p, ".crt", "") <> ".key"
        String.ends_with?(p, ".crt") and Map.has_key?(by_path, key) and by_path[p] != by_path[key]
      end)

    policy_half? = by_path["ca/policy.key.json"] != by_path["healer/policy.pub.json"]

    ca_missing? =
      by_path["ca/ca.key"] == "create" and
        Enum.any?(plan, &(&1.action == "keep" and String.ends_with?(&1.path, ".crt")))

    cond do
      policy_half? ->
        {:error,
         "#{Path.join(out, "ca/policy.key.json")} and #{Path.join(out, "healer/policy.pub.json")}: " <>
           "only one of them exists; restore the other, or remove it to make a new policy key " <>
           "(then sign the policy again)"}

      half ->
        base = String.replace_suffix(half.path, ".crt", "")

        {:error,
         "#{Path.join(out, base)}.crt and .key: only one of them exists; remove it to make both again"}

      ca_missing? ->
        {:error,
         "#{Path.join(out, "tls")} holds certificates but no CA: remove them to start again"}

      true ->
        :ok
    end
  end

  defp mode(%{secret: true}), do: "0600"
  defp mode(_), do: "0644"

  defp plan_text(out, m, plan) do
    lines =
      Enum.map_join(plan, "\n", fn f ->
        "  #{String.pad_trailing(f.action, 6)} #{String.pad_trailing(f.path, 34)} #{mode(f)}  #{f.about}"
      end)

    "heals init in #{out} (paths in healer.env under #{m["config_dir"]}):\n" <> lines
  end

  defp plan_json(out, m, plan) do
    %{
      "out" => out,
      "config_dir" => m["config_dir"],
      "writes" => false,
      "manifest" =>
        Map.drop(m, ["database_url"]) |> Map.put("database_url", m["database_url"] && "(set)"),
      "files" =>
        Enum.map(plan, fn f ->
          %{
            "path" => f.path,
            "action" => f.action,
            "mode" => mode(f),
            "secret" => f.secret,
            "about" => f.about
          }
        end),
      "env" => env_names(m)
    }
  end

  # --- Writing --------------------------------------------------------------

  defp write(out, m, plan, deps, json?) do
    create = for %{action: "create", path: p} <- plan, into: MapSet.new(), do: p

    with :ok <- private_dir(out),
         :ok <- Enum.reduce_while(folders(m), :ok, &mkdir(out, &1, &2)),
         :ok <- ca(out, m, create, deps),
         :ok <- leaves(out, m, create, deps),
         :ok <- signing_key(out, m, create),
         :ok <- secret(out, "keys/intent_log.key", create, fn -> hex(deps.rand.(32)) end),
         :ok <- policy_key(out, create),
         :ok <- policy(out, create),
         :ok <- tokens(out, m, create, deps),
         :ok <- db_password(out, m, create, deps),
         {:ok, seed} <- seed(out, m, deps),
         :ok <- approvers_file(out, seed),
         :ok <- copy_ca(out),
         {:ok, env} <- healer_env(out, m),
         :ok <- replace(out, "healer.env", env, 0o600),
         :ok <- replace(out, ".gitignore", @gitignore, 0o644),
         :ok <- k8s(out, m, env),
         :ok <- replace(out, "operator.env", operator_env(out, m), 0o644),
         :ok <- replace(out, "heals-init.json", JSON.encode!(m), 0o600) do
      done(out, m, plan, json?)
    end
  end

  defp folders(m) do
    ~w(ca healer healer/tls healer/keys probes keys tokens tokens/ingest tokens/approvers) ++
      if(m["database"] == "bundled", do: ["db"], else: []) ++
      if(m["k8s_namespace"], do: ["k8s"], else: [])
  end

  # A starter policy, valid and empty, only if there is none: it is the
  # operator's file from then on, never written again.
  # and signs it with the policy key; one that exists is never signed here.
  defp policy(out, create) do
    if "healer/policy.json" in create do
      with :ok <- replace(out, "healer/policy.json", @starter_policy, 0o644),
           {:ok, key} <-
             Heals.Policy.read_key(Path.join(out, "ca/policy.key.json"), :private) do
        replace(
          out,
          "healer/policy.json.sig",
          Heals.Policy.signature(@starter_policy, key),
          0o644
        )
      end
    else
      :ok
    end
  end

  # The operator's policy key, made once: the private half with the CA key
  # (ca/, never mounted), the public half for the healer to pin.
  defp policy_key(out, create) do
    if "ca/policy.key.json" in create do
      {private, public} = Heals.Policy.new_key()

      with :ok <-
             private_write(
               Path.join(out, "ca/policy.key.json"),
               &File.write(&1, private, [:exclusive])
             ),
           do: replace(out, "healer/policy.pub.json", public, 0o644)
    else
      :ok
    end
  end

  defp db_password(out, %{"database" => "bundled"}, create, deps),
    do: secret(out, "db/password", create, fn -> hex(deps.rand.(32)) end)

  defp db_password(_out, _m, _create, _deps), do: :ok

  defp k8s(_out, %{"k8s_namespace" => nil}, _env), do: :ok

  defp k8s(out, m, env) do
    with {:ok, files} <- K8s.render(out, m, env) do
      # A manifest from an earlier run that no longer applies (heals-db
      # after a switch to an external database) is removed, so that
      # kubectl apply -f k8s/ doesn't bring it back.
      stale(Path.join(out, "k8s"), MapSet.new(files, &elem(&1, 0)))

      Enum.reduce_while(files, :ok, &write_manifest(out, &1, &2))
    end
  end

  defp write_manifest(out, {f, yaml}, :ok) do
    case replace(out, "k8s/" <> f, yaml, 0o600) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp stale(dir, keep) do
    for f <- File.ls!(dir), String.ends_with?(f, ".yaml"), f not in keep do
      File.rm!(Path.join(dir, f))
    end
  end

  defp mkdir(out, sub, :ok) do
    case private_dir(Path.join(out, sub)) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  # A folder of ours: made 0700; one that exists must be the owner's only.
  defp private_dir(dir) do
    with :ok <- if(File.dir?(dir), do: :ok, else: mkdir_p(dir)) do
      case File.stat(dir) do
        {:ok, %{mode: mode}} when Bitwise.band(mode, 0o077) == 0 ->
          :ok

        {:ok, _} ->
          {:error, "#{dir} can be read by others: chmod 700 it (it holds keys)"}

        {:error, why} ->
          {:error, "can't use #{dir}: #{:file.format_error(why)}"}
      end
    end
  end

  defp mkdir_p(dir) do
    with :ok <- File.mkdir_p(dir), :ok <- File.chmod(dir, 0o700) do
      :ok
    else
      {:error, why} -> {:error, "can't make #{dir}: #{:file.format_error(why)}"}
    end
  end

  defp ca(out, m, create, deps) do
    if "ca/ca.key" in create do
      with {:ok, key} <- new_key(out, "ca/ca.key", m, deps) do
        openssl(
          deps,
          ["req", "-x509", "-new", "-key", key] ++
            digest(m) ++
            [
              "-days",
              "#{m["ca_days"]}",
              "-subj",
              "/CN=heals CA",
              "-addext",
              "basicConstraints=critical,CA:TRUE",
              "-addext",
              "keyUsage=critical,keyCertSign,cRLSign",
              "-out",
              Path.join(out, "ca/ca.crt")
            ]
        )
      end
    else
      :ok
    end
  end

  defp leaves(out, m, create, deps) do
    sans =
      [{"healer/tls/healer", Enum.map(m["names"], &san/1) ++ ["URI:#{@trust}/healer"]}] ++
        Enum.map(m["patients"], &{"probes/patient-#{&1}", ["URI:#{@trust}/patient/#{&1}"]}) ++
        if(m["k8s"], do: [{"probes/probe-k8s", ["URI:#{@trust}/probe/k8s"]}], else: [])

    sans
    |> Enum.filter(fn {name, _san} -> "#{name}.key" in create end)
    |> Enum.reduce_while(:ok, fn {name, san}, :ok ->
      case issue(out, name, Enum.join(san, ","), m, deps) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The CA certificate next to what uses it: the healer's mount and the
  # probes' folder.
  defp copy_ca(out) do
    case File.read(Path.join(out, "ca/ca.crt")) do
      {:ok, pem} ->
        with :ok <- replace(out, "healer/tls/ca.crt", pem, 0o644),
             do: replace(out, "probes/ca.crt", pem, 0o644)

      {:error, why} ->
        {:error, "can't read #{Path.join(out, "ca/ca.crt")}: #{:file.format_error(why)}"}
    end
  end

  defp san(name), do: if(ip?(name), do: "IP:" <> name, else: "DNS:" <> name)

  defp issue(out, name, san, m, deps) do
    csr = Path.join(out, "#{name}.csr")

    result =
      with {:ok, key} <- new_key(out, "#{name}.key", m, deps),
           :ok <-
             openssl(
               deps,
               ["req", "-new", "-key", key] ++
                 digest(m) ++
                 [
                   "-subj",
                   "/CN=#{Path.basename(name)}",
                   "-addext",
                   "subjectAltName=#{san}",
                   "-addext",
                   "extendedKeyUsage=serverAuth,clientAuth",
                   "-addext",
                   "keyUsage=critical,digitalSignature",
                   "-out",
                   csr
                 ]
             ) do
        openssl(
          deps,
          [
            "x509",
            "-req",
            "-in",
            csr,
            "-CA",
            Path.join(out, "ca/ca.crt"),
            "-CAkey",
            Path.join(out, "ca/ca.key"),
            "-set_serial",
            "0x" <> hex(deps.rand.(16))
          ] ++
            digest(m) ++
            [
              "-days",
              "#{m["days"]}",
              "-copy_extensions",
              "copy",
              "-out",
              Path.join(out, "#{name}.crt")
            ]
        )
      end

    File.rm(csr)
    result
  end

  # A private key from openssl, made in an owner-only folder, 0600, then
  # renamed into place.
  defp new_key(out, rel, m, deps) do
    path = Path.join(out, rel)

    private_write(path, fn tmp ->
      args =
        case m["alg"] do
          "p384" ->
            ["ecparam", "-name", "secp384r1", "-genkey", "-noout", "-out", tmp]

          # Seed-only keys: the form Go (crypto/x509) reads; OTP reads it too.
          "mldsa87" ->
            [
              "genpkey",
              "-algorithm",
              "ML-DSA-87",
              "-provparam",
              "ml-dsa.output_formats=seed-only",
              "-out",
              tmp
            ]
        end

      openssl(deps, args)
    end)
    |> case do
      :ok -> {:ok, path}
      error -> error
    end
  end

  # ML-DSA signs the message itself: no separate digest.
  defp digest(%{"alg" => "p384"}), do: ["-sha384"]
  defp digest(_m), do: []

  defp openssl(deps, args) do
    case deps.openssl.(args) do
      {_out, 0} ->
        :ok

      {output, status} ->
        {:error, "openssl #{hd(args)} failed (#{status}): #{String.slice(output, 0, 400)}"}
    end
  rescue
    e in ErlangError -> {:error, "can't run openssl: #{Exception.message(e)}"}
  end

  defp signing_key(out, m, create) do
    if "healer/keys/healer.key.json" in create do
      {pub, priv} = :crypto.generate_key(:mldsa87, [])

      public = %{
        "key_id" => m["key_id"],
        "algorithm" => "ml-dsa-87",
        "public" => Base.encode64(pub)
      }

      private = JSON.encode!(Map.put(public, "private", Base.encode64(priv)))

      with :ok <-
             private_write(
               Path.join(out, "healer/keys/healer.key.json"),
               &File.write(&1, private, [:exclusive])
             ) do
        replace(out, "probes/healer.pub.json", JSON.encode!(public), 0o644)
      end
    else
      :ok
    end
  end

  defp tokens(out, m, create, deps) do
    paths =
      Enum.map(m["senders"], fn {s, _} ->
        {"tokens/ingest/#{s}.token", fn -> hex(deps.rand.(32)) end}
      end) ++
        Enum.map(m["approvers"], fn {id, _} ->
          {"tokens/approvers/#{id}.token",
           fn ->
             "heals_#{hex(deps.rand.(12))}_#{Base.url_encode64(deps.rand.(32), padding: false)}"
           end}
        end)

    Enum.reduce_while(paths, :ok, fn {rel, make}, :ok ->
      case secret(out, rel, create, make) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp secret(out, rel, create, make) do
    if rel in create,
      do: private_write(Path.join(out, rel), &File.write(&1, make.() <> "\n", [:exclusive])),
      else: :ok
  end

  # approvers.json: written only when what it says changed. The same
  # approvers with the same tokens (seed/3 keeps their salts) leave the
  # file as it is, whatever its formatting.
  defp approvers_file(out, seed) do
    path = Path.join(out, "healer/approvers.json")

    if current_approvers(out) == seed and mode?(path, 0o600),
      do: :ok,
      else: replace(out, "healer/approvers.json", JSON.encode!(seed), 0o600)
  end

  defp current_approvers(out) do
    with {:ok, text} <- File.read(Path.join(out, "healer/approvers.json")),
         {:ok, %{} = seed} <- JSON.decode(text) do
      seed
    else
      _ -> nil
    end
  end

  # An approver of the existing approvers.json, by id.
  defp stored_approvers(out) do
    case current_approvers(out) do
      %{"approvers" => list} when is_list(list) ->
        for %{"id" => id} = a <- list, into: %{}, do: {id, a}

      _ ->
        %{}
    end
  end

  # The approvers' tokens as the healer stores them: the credential id,
  # a salt, and PBKDF2-HMAC-SHA-384 of the secret (as
  # Healer.Approvals.Approvers derives it). An approver already in
  # approvers.json whose salt and hash still hold for its token, with the
  # same name, roles and iterations, keeps them; any other gets a fresh salt.
  defp seed(out, m, deps) do
    stored = stored_approvers(out)

    Enum.reduce_while(Enum.sort(m["approvers"]), {:ok, []}, fn {id, roles}, {:ok, acc} ->
      path = Path.join(out, "tokens/approvers/#{id}.token")

      with {:ok, text} <- File.read(path),
           [_, cred, secret] <-
             Regex.run(~r/\Aheals_([0-9a-f]{24})_([A-Za-z0-9_-]{43})\z/, String.trim(text)) do
        entry = %{
          "id" => id,
          "name" => id,
          "roles" => roles,
          "credential" => cred,
          "iterations" => @iterations
        }

        {:cont, {:ok, [salted(entry, stored[id], secret, deps) | acc]}}
      else
        _ -> {:halt, {:error, "#{path} is not a heals personal token"}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, %{"version" => 1, "approvers" => Enum.reverse(list)}}
      error -> error
    end
  end

  defp salted(entry, stored, secret, deps) do
    if holds?(stored, entry, secret),
      do: Map.merge(entry, Map.take(stored, ["salt", "hash"])),
      else: Map.merge(entry, hashed(secret, deps.rand.(16)))
  end

  defp hashed(secret, salt),
    do: %{
      "salt" => Base.encode64(salt),
      "hash" => Base.encode64(:crypto.pbkdf2_hmac(:sha384, secret, salt, @iterations, 48))
    }

  # A stored entry that says the same as `entry` and whose hash is the
  # secret's under its own salt.
  defp holds?(%{"salt" => salt, "hash" => hash} = stored, entry, secret)
       when is_binary(salt) and is_binary(hash) do
    Map.drop(stored, ["salt", "hash"]) == entry and
      case {Base.decode64(salt), Base.decode64(hash)} do
        {{:ok, raw_salt}, {:ok, raw_hash}} when byte_size(raw_salt) == 16 ->
          :crypto.hash_equals(
            :crypto.pbkdf2_hmac(:sha384, secret, raw_salt, @iterations, 48),
            raw_hash
          )

        _ ->
          false
      end
  end

  defp holds?(_stored, _entry, _secret), do: false

  defp read_token(out, rel) do
    path = Path.join(out, rel)

    case File.read(path) do
      {:ok, text} -> {:ok, String.trim(text)}
      {:error, why} -> {:error, "can't read #{path}: #{:file.format_error(why)}"}
    end
  end

  defp healer_env(out, m) do
    dir = m["config_dir"]
    tls = fn f -> "#{dir}/tls/#{f}" end

    with {:ok, intent} <- read_token(out, "keys/intent_log.key"),
         {:ok, ingest} <- ingest_tokens(out, m),
         {:ok, db} <- database_env(out, m) do
      lines =
        [
          "# The healer's environment, written by heals init. Secret: mode 0600.",
          "# For docker run --env-file or a systemd EnvironmentFile (not shell",
          "# syntax). Paths are where healer/, next to this file, is mounted: #{dir}.",
          "HEALS_TLS_CERT=#{tls.("healer.crt")}",
          "HEALS_TLS_KEY=#{tls.("healer.key")}",
          "HEALS_TLS_CA=#{tls.("ca.crt")}",
          "HEALS_INGEST_TLS_CERT=#{tls.("healer.crt")}",
          "HEALS_INGEST_TLS_KEY=#{tls.("healer.key")}",
          "HEALS_PROBE_LINK_IP=#{m["listen"]}",
          "HEALS_INGEST_IP=#{m["listen"]}",
          "HEALS_APPROVALS_IP=#{m["listen"]}",
          "HEALS_SIGNING_KEY=#{dir}/keys/healer.key.json",
          "HEALS_INTENT_LOG_KEY=#{intent}",
          "HEALS_APPROVERS_FILE=#{dir}/approvers.json",
          "HEALS_POLICY_FILE=#{dir}/policy.json",
          "HEALS_POLICY_PUBKEY=#{dir}/policy.pub.json"
        ] ++
          if(ingest != "", do: ["HEALS_INGEST_TOKENS=#{ingest}"], else: []) ++
          if(m["k8s"], do: ["HEALS_MULTI_PATIENT_PROBES=k8s:*"], else: []) ++
          db

      {:ok, Enum.join(lines, "\n") <> "\n"}
    end
  end

  # The bundled Postgres listens on the healer's loopback (Compose: the
  # healer in its network namespace; the chart: a sidecar), as user heals,
  # database heals.
  defp database_env(out, %{"database" => "bundled"}) do
    with {:ok, pw} <- read_token(out, "db/password"),
         do: {:ok, ["DATABASE_URL=ecto://heals:#{pw}@127.0.0.1:5432/heals"]}
  end

  defp database_env(_out, m) do
    {:ok,
     if(m["database_url"],
       do: ["DATABASE_URL=#{m["database_url"]}"],
       else: ["# DATABASE_URL=ecto://heals:<password>@<host>:5432/heals (required)"]
     ) ++
       if(m["db_ca"],
         do: ["HEALS_DB_CA=#{m["db_ca"]}"],
         else: ["# HEALS_DB_CA=<CA file>   (required for a database host that isn't loopback)"]
       )}
  end

  # patients=token;... (Healer.RuntimeConfig.ingest_tokens/1)
  defp ingest_tokens(out, m) do
    m["senders"]
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {s, patients}, {:ok, acc} ->
      case read_token(out, "tokens/ingest/#{s}.token") do
        {:ok, t} -> {:cont, {:ok, ["#{Enum.join(patients, ",")}=#{t}" | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, list |> Enum.reverse() |> Enum.join(";")}
      error -> error
    end
  end

  defp env_names(m) do
    ~w(HEALS_TLS_CERT HEALS_TLS_KEY HEALS_TLS_CA HEALS_INGEST_TLS_CERT HEALS_INGEST_TLS_KEY
       HEALS_PROBE_LINK_IP HEALS_INGEST_IP HEALS_APPROVALS_IP HEALS_SIGNING_KEY
       HEALS_INTENT_LOG_KEY HEALS_APPROVERS_FILE HEALS_POLICY_FILE HEALS_POLICY_PUBKEY) ++
      if(m["senders"] != %{}, do: ["HEALS_INGEST_TOKENS"], else: []) ++
      if(m["k8s"], do: ["HEALS_MULTI_PATIENT_PROBES"], else: []) ++
      if(m["database"] == "bundled" or m["database_url"], do: ["DATABASE_URL"], else: []) ++
      if(m["db_ca"], do: ["HEALS_DB_CA"], else: [])
  end

  @doc """
  What the CLI adds when the CA or token file `operator.env` names is
  missing: its paths are absolute, so a moved folder needs `heals init`
  again in it, which writes them anew.
  """
  @spec moved_hint() :: String.t()
  def moved_hint,
    do:
      " (moved the heals folder? Run heals init --out <folder> --yes in its new place: " <>
        "it rewrites operator.env)"

  defp operator_env(out, m) do
    admin = m["approvers"] |> Map.keys() |> Enum.sort() |> hd()

    """
    # The heals CLI's environment on this machine, written by heals init:
    #   set -a; . #{Path.join(out, "operator.env")}; set +a; heals whoami
    # Its paths are absolute. Moved or copied this folder? Run heals init
    # again in it (heals init --out <folder> --yes): it writes them anew.
    HEALS_URL=#{m["operator_url"]}
    HEALS_CA=#{Path.join(out, "ca/ca.crt")}
    HEALS_TOKEN_FILE=#{Path.join(out, "tokens/approvers/#{admin}.token")}
    """
  end

  # The ingest principal the healer names a token's sender by
  # (ingest: and the first 12 hex digits of the token's SHA-256).
  defp principal(out, sender) do
    case read_token(out, "tokens/ingest/#{sender}.token") do
      {:ok, t} -> "ingest:" <> String.slice(hex(:crypto.hash(:sha256, t)), 0, 12)
      _ -> "-"
    end
  end

  defp done(out, m, plan, true) do
    {:ok,
     JSON.encode!(
       plan_json(out, m, plan)
       |> Map.put("writes", true)
       |> Map.put("policy_signature", signature_state(policy_signature(out)))
       |> Map.put("senders", Map.new(m["senders"], fn {s, _} -> {s, principal(out, s)} end))
       |> Map.put("k8s_runbook_examples", Enum.map(runbook_examples(m), &to_map/1))
     )}
  end

  defp done(out, m, plan, false) do
    senders =
      Enum.map_join(Enum.sort(m["senders"]), "", fn {s, p} ->
        "  ingest sender #{s} (#{Enum.join(p, ",")}) is #{principal(out, s)} in runbooks' senders\n"
      end)

    {:ok,
     plan_text(out, m, plan) <>
       "\n\n" <>
       senders <>
       """
         healer/policy.json is the healing policy (runbooks, security_signals, modes,
         quiet_after_ms), read when the healer starts, only signed by the policy key
         (ca/policy.key.json: keep it with the CA key). Edit it, sign it
         (heals policy sign --key #{Path.join(out, "ca/policy.key.json")} #{Path.join(out, "healer/policy.json")}),
         #{policy_hint(out, m)} README.md: Policy file.
         #{signature_line(out)}
       #{runbook_text(m)}
       Next:
         #{next(out, m)}
         #{doctor(out, m)}
       """}
  end

  # A runbook per heal-k8s patient to start from. A runbook's source is
  # exact or left out, and left out it matches every source, pod/<name>
  # included (a pod speaks for itself until its deployment's quorum), so a
  # starter can't cover "any deployment" of a patient: it names one, for the
  # operator to fill in. rollback_rollout returns only to a revision
  # heal-k8s marked known-good, and refuses when the running one is.
  defp runbook_examples(m) do
    for {patient, nss} <- Enum.sort(m["k8s_patients"] || %{}) do
      many? = length(nss) > 1

      params =
        [{"workload", "{{source}}"}] ++ if(many?, do: [{"namespace", "{{namespace}}"}], else: [])

      [
        {"name", "#{patient}/<deployment>/crash_after_deploy"},
        {"patient", patient},
        {"kind", "crash"},
        {"source", "deployment/<deployment>"}
      ] ++
        if(many?, do: [{"namespace", "<#{Enum.join(nss, " or ")}>"}], else: []) ++
        [
          {"executor", "probe:k8s"},
          {"senders", ["probe:k8s"]},
          {"reason",
           "<deployment> crash-loops after a deploy: return it to its last known-good revision."},
          {"steps", [[{"remedy", "rollback_rollout"}, {"params", params}]]}
        ]
    end
  end

  defp runbook_text(m) do
    case runbook_examples(m) do
      [] ->
        ""

      examples ->
        """

          heal-k8s treats nothing yet: the starter policy has no runbooks, and a runbook
          names one deployment (its source is exact). Per deployment to heal, add one to
          "runbooks" in healer/policy.json, with <deployment> filled in, then sign and load it:
        #{Enum.map_join(examples, ",\n", &runbook_lines/1)}
        """
    end
  end

  # One key a line, indented under the paragraph.
  defp runbook_lines(pairs) do
    body =
      Enum.map_join(pairs, ",\n     ", fn {k, v} -> JSON.encode!(k) <> ": " <> ordered_json(v) end)

    "    {" <> body <> "}"
  end

  defp to_map([{_k, _v} | _] = pairs), do: Map.new(pairs, fn {k, v} -> {k, to_map(v)} end)
  defp to_map(list) when is_list(list), do: Enum.map(list, &to_map/1)
  defp to_map(v), do: v

  # JSON with the keys in the order given ([{key, value}] for an object).
  defp ordered_json([{_k, _v} | _] = pairs),
    do:
      "{" <>
        Enum.map_join(pairs, ", ", fn {k, v} -> JSON.encode!(k) <> ": " <> ordered_json(v) end) <>
        "}"

  defp ordered_json(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ", ", &ordered_json/1) <> "]"

  defp ordered_json(v), do: JSON.encode!(v)

  defp signature_state(:verifies), do: "verifies"
  defp signature_state(:missing), do: "missing"
  defp signature_state({:invalid, _why}), do: "invalid"

  defp signature_line(out) do
    case policy_signature(out) do
      :verifies ->
        "healer/policy.json.sig: verifies."

      :missing ->
        "WARNING: healer/policy.json.sig is missing: the healer will refuse to start. Sign it."

      {:invalid, why} ->
        "WARNING: healer/policy.json.sig doesn't verify (#{why}): the healer will refuse " <>
          "to start. heals init never signs an edited policy: sign it."
    end
  end

  # How a signed policy is put in force: on Kubernetes the ConfigMap, then
  # heals policy reload (the policy_reload role) once the kubelet updated
  # the mounted files; with Compose a restart, since it mounts each file as
  # it was when the container was made, so a replaced file isn't seen.
  defp policy_hint(out, %{"k8s_namespace" => ns}) when is_binary(ns),
    do: """
    then update its ConfigMap (heals init --out #{out} --yes, then
      kubectl apply -f #{Path.join(out, "k8s/heals-healer-policy.yaml")}), wait about a minute
      for the kubelet to update the mounted files, and run heals policy reload (the
      policy_reload role; deploy/helm/heals/README.md, Notes).\
    """

  defp policy_hint(_out, _m),
    do: """
    then recreate the healer (Compose: docker compose -f compose.yaml
      -f compose.operator.yaml up -d --force-recreate healer). Compose mounts each file as it
      was when the container was made, so heals policy reload doesn't see a replaced file.\
    """

  # heals doctor where it reaches the healer: in the healer's pod on
  # Kubernetes (the approvals API is not published outside the cluster;
  # the chart's NOTES also give the port-forward way), else on this
  # machine through operator.env.
  defp doctor(out, %{"k8s_namespace" => ns} = m) when is_binary(ns) do
    admin = m["approvers"] |> Map.keys() |> Enum.sort() |> hd()
    token = Path.join(out, "tokens/approvers/#{admin}.token")

    """
    kubectl -n #{ns} exec -i heals-healer-0 -c healer -- \\
        heals doctor --token-file /dev/stdin --url https://localhost:7490 --ca /etc/heals/tls/ca.crt \\
        --rpc '/app/bin/healer rpc' < #{token}\
    """
  end

  defp doctor(out, _m),
    do: "set -a; . #{Path.join(out, "operator.env")}; set +a; heals doctor"

  # The chart at this CLI's version (Helm finds no release candidate
  # without --version), with the database chosen here (the chart has no
  # default) and heal-k8s's patients; their namespaces must exist first.
  defp next(out, %{"k8s_namespace" => ns} = m) when is_binary(ns) do
    patients = m["k8s_patients"] || %{}

    creates =
      patients
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.reject(&(&1 == ns))
      |> Enum.map(&"kubectl create namespace #{&1}\n  ")

    {patients_json, patients_note} =
      if patients == %{},
        do:
          {~s({"<patient>":["<namespace>"]}),
           "# heal-k8s's patients: heals init --k8s-patient <patient>:<namespace>\n  "},
        else: {JSON.encode!(patients), ""}

    tag = "v" <> @cli_version

    """
    kubectl apply -f #{Path.join(out, "k8s")}/
      #{creates}#{patients_note}# Images by tag: pin their digests instead (images.*.digest), deploy/helm/heals/README.md step 1
      helm install heals oci://docker.io/milsiz/heals-chart --version #{@cli_version} -n #{ns} \\
        --set images.healer.tag=#{tag} --set images.k8s.tag=#{tag} \\
        --set-json 'healK8s.patients=#{patients_json}' \\
        --set healer.policy.configMap=heals-healer-policy \\
        #{chart_database(m)}\
    """
  end

  # Compose resolves HEALS_DIR (default ./heals) from its own folder: run
  # there, naming the folder unless it is ./heals.
  defp next(out, _m) do
    dir = if out == Path.expand("heals"), do: "", else: "HEALS_DIR=#{out} "

    "#{dir}docker compose -f compose.yaml -f compose.operator.yaml up -d    # in the Compose folder: deploy/compose/README.md, 3. Start"
  end

  defp chart_database(%{"database" => "bundled"}), do: "--set database.bundled.enabled=true"

  defp chart_database(m),
    do:
      "--set database.external.enabled=true" <>
        if(m["db_ca"], do: " --set database.external.caSecret=heals-db-ca", else: "")

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  # --- Files ----------------------------------------------------------------

  # Writes a file through `fun` (given a path to write to) in a new
  # owner-only folder next to it, makes it 0600 and renames it into place,
  # so no one else can open it, even for a moment.
  defp private_write(path, fun) do
    dir = Path.dirname(path)

    private =
      Path.join(
        dir,
        ".#{Path.basename(path)}.#{Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)}"
      )

    tmp = Path.join(private, "f")

    result =
      with :ok <- File.mkdir(private),
           :ok <- File.chmod(private, 0o700),
           :ok <- fun.(tmp),
           :ok <- File.chmod(tmp, 0o600) do
        File.rename(tmp, path)
      end

    File.rm(tmp)
    File.rmdir(private)

    case result do
      :ok ->
        :ok

      {:error, why} when is_atom(why) ->
        {:error, "can't write #{path}: #{:file.format_error(why)}"}

      {:error, text} ->
        {:error, text}
    end
  end

  # A file of these bytes and this mode already is left as it is: same
  # inode, same mtime (a running container that bind-mounts it keeps it).
  defp replace(out, rel, body, mode) do
    path = Path.join(out, rel)
    if same?(path, body, mode), do: :ok, else: rewrite(path, body, mode)
  end

  defp same?(path, body, mode),
    do: mode?(path, mode) and File.read(path) == {:ok, IO.iodata_to_binary(body)}

  # A regular file (not a link) of this mode.
  defp mode?(path, mode) do
    case File.lstat(path) do
      {:ok, %{type: :regular, mode: m}} -> Bitwise.band(m, 0o777) == mode
      _ -> false
    end
  end

  defp rewrite(path, body, 0o600),
    do: private_write(path, &File.write(&1, body, [:exclusive]))

  defp rewrite(path, body, mode) do
    private_write(path, fn tmp ->
      with :ok <- File.write(tmp, body, [:exclusive]), do: File.chmod(tmp, mode)
    end)
    |> case do
      :ok -> File.chmod(path, mode) |> ok_or(path)
      error -> error
    end
  end

  defp ok_or(:ok, _path), do: :ok
  defp ok_or({:error, why}, path), do: {:error, "can't chmod #{path}: #{:file.format_error(why)}"}
end
