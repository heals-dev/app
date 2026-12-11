import Config

if key = System.get_env("HEALS_SIGNING_KEY") do
  config :healer, :signing, key_file: key, generate_if_missing: false
end

if key = System.get_env("HEALS_INTENT_LOG_KEY") do
  config :healer, :intent_log, key: key
end

if System.get_env("HEALS_KILL_SWITCH") == "1" do
  config :healer, :healing, kill_switch: true
end

if mode = System.get_env("HEALS_AUTONOMY") do
  config :healer, :healing, mode: String.to_existing_atom(mode)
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
# report for ("*" for any).
if tokens = System.get_env("HEALS_INGEST_TOKENS") do
  parsed =
    for entry <- String.split(tokens, ";", trim: true) do
      [patients, token] = String.split(entry, "=", parts: 2)

      %{
        token: token,
        patients: if(patients == "*", do: :any, else: String.split(patients, ",", trim: true))
      }
    end

  config :healer, :http_ingest, tokens: parsed
end

if port = System.get_env("HEALS_INGEST_PORT") do
  config :healer, :http_ingest, port: String.to_integer(port)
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

if file = System.get_env("HEALS_APPROVAL_WEBHOOKS_FILE") do
  config :healer, :approvals, webhooks_file: file
end

if expiry = System.get_env("HEALS_APPROVAL_EXPIRY_MS") do
  config :healer, :approvals, expiry_ms: String.to_integer(expiry)
end

# Health contracts from a JSON file, after config :healer, :contracts. A bad
# contract stops the healer (Healer.Healing.Contracts).
if file = System.get_env("HEALS_CONTRACTS_FILE") do
  config :healer, :contracts_file, file
end
