defmodule Heals.Init.K8s do
  @moduledoc """
  `heals init --k8s-namespace <ns>`: the Kubernetes objects the Helm chart
  (`deploy/helm/heals`) reads by name, as manifests in `k8s/`, so that
  `kubectl apply -f <out>/k8s/` loads them all:

  | File | Object | Keys |
  |------|--------|------|
  | `00-namespace.yaml` | Namespace `<ns>` | |
  | `heals-healer-tls.yaml` | Secret (kubernetes.io/tls) | `tls.crt`, `tls.key`, `ca.crt` |
  | `heals-healer-keys.yaml` | Secret | `healer.key.json`, `approvers.json`, `policy.pub.json` |
  | `heals-healer-env.yaml` | Secret | every variable of `healer.env` |
  | `heals-healer-pub.yaml` | ConfigMap | `healer.pub.json` |
  | `heals-healer-policy.yaml` | ConfigMap | `policy.json` and `policy.json.sig` (`healer/`, as they are now) |
  | `heals-k8s-tls.yaml` | Secret (kubernetes.io/tls), with `--k8s` | `tls.crt`, `tls.key`, `ca.crt` |
  | `heals-db.yaml` | Secret, with the bundled database | `password` |
  | `heals-db-ca.yaml` | Secret, with `--db-ca` (a file here) | `ca.crt` |

  The names are the chart's defaults (`values.yaml`: `healer.secrets`,
  `healK8s.secrets`, `healK8s.healerKeyConfigMap`,
  `database.bundled.passwordSecret`, `database.external.caSecret`), but
  for the policy's, which the chart mounts only when `healer.policy.configMap`
  names it (the `helm install` line of `heals init` sets it). The
  chart sets every path and listen address itself, so `healer.env`'s paths
  don't matter in the cluster. Every file is 0600: they hold the healer's
  keys and tokens.
  """

  @labels "    app.kubernetes.io/part-of: heals\n    app.kubernetes.io/managed-by: heals-init\n"

  @doc "The manifest files for manifest `m`, as paths under `k8s/`, in plan order."
  @spec files(map()) :: [{String.t(), String.t()}]
  def files(m) do
    [
      {"00-namespace.yaml", "the namespace #{m["k8s_namespace"]}"},
      {"heals-healer-tls.yaml", "Secret heals-healer-tls: the healer's certificate"},
      {"heals-healer-keys.yaml", "Secret heals-healer-keys: signing key, approvers"},
      {"heals-healer-env.yaml", "Secret heals-healer-env: healer.env"},
      {"heals-healer-pub.yaml", "ConfigMap heals-healer-pub: the public key probes pin"},
      {"heals-healer-policy.yaml", "ConfigMap heals-healer-policy: healer/policy.json"}
    ] ++
      if(m["k8s"],
        do: [{"heals-k8s-tls.yaml", "Secret heals-k8s-tls: heal-k8s's certificate"}],
        else: []
      ) ++
      db_files(m)
  end

  defp db_files(%{"database" => "bundled"}),
    do: [{"heals-db.yaml", "Secret heals-db: the bundled Postgres' password"}]

  defp db_files(%{"db_ca" => ca}) when is_binary(ca),
    do: [{"heals-db-ca.yaml", "Secret heals-db-ca: the database server's CA"}]

  defp db_files(_m), do: []

  @doc """
  The manifests' contents, read from what `heals init` wrote under `out`:
  `{:ok, [{file, yaml}]}` or `{:error, text}`.
  """
  @spec render(Path.t(), map(), String.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, String.t()}
  def render(out, m, env) do
    ns = m["k8s_namespace"]
    read = fn rel -> read(Path.join(out, rel)) end

    with {:ok, crt} <- read.("healer/tls/healer.crt"),
         {:ok, key} <- read.("healer/tls/healer.key"),
         {:ok, ca} <- read.("healer/tls/ca.crt"),
         {:ok, signing} <- read.("healer/keys/healer.key.json"),
         {:ok, approvers} <- read.("healer/approvers.json"),
         {:ok, pub} <- read.("probes/healer.pub.json"),
         {:ok, policy} <- read.("healer/policy.json"),
         {:ok, policy_pub} <- read.("healer/policy.pub.json"),
         {:ok, k8s} <- k8s_tls(out, m, ns),
         {:ok, db} <- db(out, m, ns) do
      {:ok,
       [
         {"00-namespace.yaml",
          "apiVersion: v1\nkind: Namespace\nmetadata:\n  name: #{ns}\n  labels:\n" <> @labels},
         {"heals-healer-tls.yaml",
          secret(ns, "heals-healer-tls", "kubernetes.io/tls", [
            {"tls.crt", crt},
            {"tls.key", key},
            {"ca.crt", ca}
          ])},
         {"heals-healer-keys.yaml",
          secret(ns, "heals-healer-keys", "Opaque", [
            {"healer.key.json", signing},
            {"approvers.json", approvers},
            {"policy.pub.json", policy_pub}
          ])},
         {"heals-healer-env.yaml", secret(ns, "heals-healer-env", "Opaque", env_pairs(env))},
         {"heals-healer-pub.yaml",
          config_map(ns, "heals-healer-pub", [{"healer.pub.json", pub}])},
         {"heals-healer-policy.yaml",
          config_map(ns, "heals-healer-policy", [{"policy.json", policy} | sig(out)])}
       ] ++ k8s ++ db}
    end
  end

  # The policy's signature if there is one (heals init never signs an
  # edited policy): without it the healer says so at start.
  defp sig(out) do
    case File.read(Path.join(out, "healer/policy.json.sig")) do
      {:ok, body} -> [{"policy.json.sig", body}]
      _ -> []
    end
  end

  defp k8s_tls(out, %{"k8s" => true}, ns) do
    with {:ok, crt} <- read(Path.join(out, "probes/probe-k8s.crt")),
         {:ok, key} <- read(Path.join(out, "probes/probe-k8s.key")),
         {:ok, ca} <- read(Path.join(out, "probes/ca.crt")) do
      {:ok,
       [
         {"heals-k8s-tls.yaml",
          secret(ns, "heals-k8s-tls", "kubernetes.io/tls", [
            {"tls.crt", crt},
            {"tls.key", key},
            {"ca.crt", ca}
          ])}
       ]}
    end
  end

  defp k8s_tls(_out, _m, _ns), do: {:ok, []}

  defp db(out, %{"database" => "bundled"}, ns) do
    with {:ok, pw} <- read(Path.join(out, "db/password")),
         do:
           {:ok,
            [{"heals-db.yaml", secret(ns, "heals-db", "Opaque", [{"password", String.trim(pw)}])}]}
  end

  defp db(_out, %{"db_ca" => ca}, ns) when is_binary(ca) do
    with {:ok, pem} <- read(ca),
         do: {:ok, [{"heals-db-ca.yaml", secret(ns, "heals-db-ca", "Opaque", [{"ca.crt", pem}])}]}
  end

  defp db(_out, _m, _ns), do: {:ok, []}

  defp read(path) do
    case File.read(path) do
      {:ok, body} -> {:ok, body}
      {:error, why} -> {:error, "can't read #{path}: #{:file.format_error(why)}"}
    end
  end

  # KEY=value lines of healer.env, comments left out.
  defp env_pairs(env) do
    for line <- String.split(env, "\n"),
        not String.starts_with?(line, "#"),
        [k, v] <- [String.split(line, "=", parts: 2)],
        k != "",
        do: {k, v}
  end

  defp secret(ns, name, type, pairs) do
    data = Enum.map_join(pairs, "", fn {k, v} -> "  #{k}: #{Base.encode64(v)}\n" end)

    "apiVersion: v1\nkind: Secret\nmetadata:\n  name: #{name}\n  namespace: #{ns}\n  labels:\n" <>
      @labels <> "type: #{type}\ndata:\n" <> data
  end

  # A ConfigMap's value is JSON text: written as a YAML double-quoted
  # scalar (JSON's string escapes are YAML's).
  defp config_map(ns, name, pairs) do
    data = Enum.map_join(pairs, "", fn {k, v} -> "  #{k}: #{JSON.encode!(v)}\n" end)

    "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: #{name}\n  namespace: #{ns}\n  labels:\n" <>
      @labels <> "data:\n" <> data
  end
end
