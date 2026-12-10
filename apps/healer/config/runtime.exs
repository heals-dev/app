import Config

if url = System.get_env("DATABASE_URL") do
  config :healer, Healer.Repo, url: url
end

if cert = System.get_env("HEALS_TLS_CERT") do
  config :healer, :probe_link,
    tls: [
      certfile: cert,
      keyfile: System.fetch_env!("HEALS_TLS_KEY"),
      cacertfile: System.fetch_env!("HEALS_TLS_CA")
    ]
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

if token = System.get_env("HEALS_INGEST_TOKEN") do
  config :healer, :http_ingest, token: token
end

if port = System.get_env("HEALS_INGEST_PORT") do
  config :healer, :http_ingest, port: String.to_integer(port)
end

if port = System.get_env("HEALS_PROBE_LINK_PORT") do
  config :healer, :probe_link, port: String.to_integer(port)
end
