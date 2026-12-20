import Config

if key = System.get_env("HEALS_SIGNING_KEY") do
  config :healer, :signing, key_file: key, generate_if_missing: false
end

# The tests' published key stops the healer anywhere but in the tests.
if key = System.get_env("HEALS_INTENT_LOG_KEY") do
  config :healer, :intent_log, key: Healer.RuntimeConfig.intent_log_key(key, config_env())
end

# A head of the intent log kept outside the database: checked at boot
# (Healer.Healing.IntentLog.last/1). A wrong value stops the healer.
if anchor = System.get_env("HEALS_INTENT_LOG_ANCHOR") do
  config :healer, :intent_log, anchor: Healer.RuntimeConfig.intent_log_anchor(anchor)
end

# A value that is not recognised stops the healer (Healer.RuntimeConfig):
# neither may fail open.
if switch = System.get_env("HEALS_KILL_SWITCH") do
  if Healer.RuntimeConfig.kill_switch(switch), do: config(:healer, :healing, kill_switch: true)
end

if mode = System.get_env("HEALS_AUTONOMY") do
  config :healer, :healing, mode: Healer.RuntimeConfig.autonomy(mode)
end

if url = System.get_env("DATABASE_URL") do
  config :healer, Healer.Repo, url: url
end

# Required for any database host that isn't loopback (Healer.Repo).
if ca = System.get_env("HEALS_DB_CA") do
  config :healer, Healer.Repo, ssl_cacertfile: ca
end

if cert = System.get_env("HEALS_TLS_CERT") do
  config :healer, :probe_link,
    tls: [
      certfile: cert,
      keyfile: System.fetch_env!("HEALS_TLS_KEY"),
      cacertfile: System.fetch_env!("HEALS_TLS_CA")
    ]
end

if System.get_env("HEALS_INSECURE_LOOPBACK") == "1" do
  config :healer, :probe_link, insecure_loopback: true
end

if System.get_env("HEALS_INSECURE_LOOPBACK_ACT") == "1" do
  config :healer, :probe_link, insecure_loopback_act: true
end

if ip = System.get_env("HEALS_PROBE_LINK_IP") do
  {:ok, parsed} = ip |> String.to_charlist() |> :inet.parse_address()
  config :healer, :probe_link, ip: parsed
end

# "k8s:*" or "k8s:checkout,payments;other:*"
if probes = System.get_env("HEALS_MULTI_PATIENT_PROBES") do
  parsed =
    for entry <- String.split(probes, ";", trim: true), into: %{} do
      [id, patients] = String.split(entry, ":", parts: 2)
      {id, if(patients == "*", do: :any, else: String.split(patients, ",", trim: true))}
    end

  config :healer, :probe_link, multi_patient_probes: parsed
end

if cert = System.get_env("HEALS_INGEST_TLS_CERT") do
  config :healer, :http_ingest,
    tls: [certfile: cert, keyfile: System.fetch_env!("HEALS_INGEST_TLS_KEY")]
end

if ip = System.get_env("HEALS_INGEST_IP") do
  {:ok, parsed} = ip |> String.to_charlist() |> :inet.parse_address()
  config :healer, :http_ingest, ip: parsed
end

if System.get_env("HEALS_INGEST_INSECURE_LOOPBACK") in ["1", "true"] do
  config :healer, :http_ingest, insecure_loopback: true
end

if token = System.get_env("HEALS_INGEST_TOKEN") do
  config :healer, :http_ingest, token: token
end

# "checkout,payments=<token>;*=<token>": each token with the patients it may
# report for ("*" for any). A malformed entry stops the healer, without
# printing the token (Healer.RuntimeConfig).
if tokens = System.get_env("HEALS_INGEST_TOKENS") do
  config :healer, :http_ingest, tokens: Healer.RuntimeConfig.ingest_tokens(tokens)
end

if port = System.get_env("HEALS_INGEST_PORT") do
  config :healer, :http_ingest, port: String.to_integer(port)
end

# Proxies whose forwarding header names the client (Healer.HTTP.Forwarded):
# "127.0.0.2/32,10.0.0.0/8". A bad entry stops the healer.
if proxies = System.get_env("HEALS_INGEST_TRUSTED_PROXIES") do
  config :healer, :http_ingest,
    trusted_proxies: Healer.RuntimeConfig.trusted_proxies(proxies, "HEALS_INGEST_TRUSTED_PROXIES")
end

if header = System.get_env("HEALS_INGEST_FORWARDED_HEADER") do
  config :healer, :http_ingest, forwarded_header: String.downcase(String.trim(header))
end

# Revoked probe certificates: SPIFFE URIs and serial numbers (hex). A bad
# entry stops the healer from starting (Healer.ProbeLink.Identity).
if ids = System.get_env("HEALS_DENY_IDS") do
  config :healer, :probe_link, deny_ids: Healer.ProbeLink.Identity.deny_ids(ids)
end

if serials = System.get_env("HEALS_DENY_SERIALS") do
  config :healer, :probe_link, deny_serials: Healer.ProbeLink.Identity.deny_serials(serials)
end

if port = System.get_env("HEALS_PROBE_LINK_PORT") do
  config :healer, :probe_link, port: String.to_integer(port)
end

# The approvals API (Healer.Approvals.Transport): its own certificate, or the
# HTTP ingest's.
approvals_cert =
  System.get_env("HEALS_APPROVALS_TLS_CERT") || System.get_env("HEALS_INGEST_TLS_CERT")

if approvals_cert do
  approvals_key =
    System.get_env("HEALS_APPROVALS_TLS_KEY") || System.fetch_env!("HEALS_INGEST_TLS_KEY")

  config :healer, :approvals_api, tls: [certfile: approvals_cert, keyfile: approvals_key]
end

if ip = System.get_env("HEALS_APPROVALS_IP") do
  {:ok, parsed} = ip |> String.to_charlist() |> :inet.parse_address()
  config :healer, :approvals_api, ip: parsed
end

if port = System.get_env("HEALS_APPROVALS_PORT") do
  config :healer, :approvals_api, port: String.to_integer(port)
end

if proxies = System.get_env("HEALS_APPROVALS_TRUSTED_PROXIES") do
  config :healer, :approvals_api,
    trusted_proxies:
      Healer.RuntimeConfig.trusted_proxies(proxies, "HEALS_APPROVALS_TRUSTED_PROXIES")
end

if header = System.get_env("HEALS_APPROVALS_FORWARDED_HEADER") do
  config :healer, :approvals_api, forwarded_header: String.downcase(String.trim(header))
end

if file = System.get_env("HEALS_APPROVAL_WEBHOOKS_FILE") do
  config :healer, :approvals, webhooks_file: file
end

if expiry = System.get_env("HEALS_APPROVAL_EXPIRY_MS") do
  config :healer, :approvals, expiry_ms: String.to_integer(expiry)
end

# Grant bounds (Healer.Grants): the furthest end and the largest budget a
# grant may have. Defaults 30 days and 100 heals; ceilings 365 and 10000.
if days = System.get_env("HEALS_GRANT_MAX_DAYS") do
  config :healer, Healer.Grants,
    max_days: Healer.RuntimeConfig.grant_bound(days, "HEALS_GRANT_MAX_DAYS", 365)
end

if heals = System.get_env("HEALS_GRANT_MAX_HEALS") do
  config :healer, Healer.Grants,
    max_heals: Healer.RuntimeConfig.grant_bound(heals, "HEALS_GRANT_MAX_HEALS", 10_000)
end

# Health contracts from a JSON file, after config :healer, :contracts. A bad
# contract stops the healer (Healer.Healing.Contracts).
if file = System.get_env("HEALS_CONTRACTS_FILE") do
  config :healer, :contracts_file, file
end

# The healing policy (runbooks, security signal rules, modes, the quiet
# period) from a JSON file, read once at start (Healer.Healing.PolicyFile),
# signed by the operator's policy key. A bad or unsigned file stops the
# healer. Empty: none (the chart sets it so to
# override the env Secret when it mounts no policy).
case System.get_env("HEALS_POLICY_FILE") do
  nil -> :ok
  "" -> :ok
  file -> config :healer, :policy_file, file
end

# The operator's policy public key the policy file must be signed by
# (Healer.Healing.PolicySignature): required with HEALS_POLICY_FILE.
case System.get_env("HEALS_POLICY_PUBKEY") do
  nil -> :ok
  "" -> :ok
  file -> config :healer, :policy_pubkey, file
end

# One OIDC provider for approvers (Healer.Approvals.OIDC); setting the issuer
# turns the method on next to personal tokens.
if issuer = System.get_env("HEALS_OIDC_ISSUER") do
  list = fn name ->
    case System.get_env(name) do
      nil -> nil
      text -> text |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    end
  end

  atoms = fn name, allowed ->
    if names = list.(name) do
      Enum.map(names, fn n ->
        Enum.find(allowed, &(Atom.to_string(&1) == n)) ||
          raise ArgumentError, "#{name}: unknown value #{inspect(n)}"
      end)
    end
  end

  provider =
    [
      issuer: issuer,
      client_id: System.fetch_env!("HEALS_OIDC_CLIENT_ID"),
      audience: System.get_env("HEALS_OIDC_AUDIENCE"),
      ca_file: System.get_env("HEALS_OIDC_CA"),
      map_by: atoms.("HEALS_OIDC_MAP_BY", [:subject, :email]),
      email_domains: list.("HEALS_OIDC_EMAIL_DOMAINS"),
      token_types: atoms.("HEALS_OIDC_TOKEN_TYPES", [:id_token, :access_token]),
      groups_claim: System.get_env("HEALS_OIDC_GROUPS_CLAIM"),
      # "oncall:checkout/*=approve,*=deny;admins:*=kill_switch" (a group name
      # without ":"); off unless set.
      group_roles:
        if text = System.get_env("HEALS_OIDC_GROUP_ROLES") do
          for entry <- String.split(text, ";", trim: true) do
            case String.split(entry, ":", parts: 2) do
              [group, roles] ->
                {String.trim(group), String.split(roles, ",", trim: true)}

              _ ->
                raise ArgumentError,
                      "HEALS_OIDC_GROUP_ROLES: #{inspect(entry)} is not group:glob=role,..."
            end
          end
        end
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)

  config :healer, :approvals,
    identities: [Healer.Approvals.Approvers.Token, Healer.Approvals.OIDC],
    # Config merges keyword lists: the other oidc settings stay.
    oidc: [providers: [provider]]
end

# HEALS_SETTLE_MS: how long a fix is watched before its verdict. Milliseconds, or
# none / off / unlimited to keep watching with no verdict: the fix stays in place.
if settle = System.get_env("HEALS_SETTLE_MS") do
  value =
    if settle in ["none", "off", "unlimited"],
      do: :infinity,
      else: String.to_integer(settle)

  healing = Application.get_env(:healer, :healing, [])
  config :healer, :healing, Keyword.put(healing, :settle_ms, value)
end
