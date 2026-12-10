import Config

if url = System.get_env("DATABASE_URL") do
  config :healer, Healer.Repo, url: url
end

if port = System.get_env("AFAIK_PROBE_LINK_PORT") do
  config :healer, :probe_link, port: String.to_integer(port)
end
