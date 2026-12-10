import Config

if url = System.get_env("DATABASE_URL") do
  config :healer, Healer.Repo, url: url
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
