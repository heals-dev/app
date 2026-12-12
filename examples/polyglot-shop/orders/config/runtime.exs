import Config

# The healer and the TLS files come from the pod (tools/dev/playground.sh):
# HEALS_HEALER, HEALS_TLS_CERT/KEY/CA, HEALS_HEALER_KEY.
config :orders,
  healer: System.get_env("HEALS_HEALER"),
  tls:
    (if cert = System.get_env("HEALS_TLS_CERT") do
       [
         certfile: cert,
         keyfile: System.fetch_env!("HEALS_TLS_KEY"),
         cacertfile: System.fetch_env!("HEALS_TLS_CA")
       ]
     end),
  healer_keys: System.get_env("HEALS_HEALER_KEY", "") |> String.split(",", trim: true),
  checkout_url: System.get_env("CHECKOUT_URL"),
  # LISTEN_ADDR (host:port), by default 127.0.0.1:8080: run outside a
  # cluster, the fault switches are for this machine only. The cluster's
  # manifests set LISTEN_ADDR=:8080 (every interface).
  listen:
    (case String.split(System.get_env("LISTEN_ADDR", "127.0.0.1:8080"), ":") |> Enum.split(-1) do
       {host, [port]} ->
         ip =
           case Enum.join(host, ":") |> String.trim_leading("[") |> String.trim_trailing("]") do
             "" ->
               :any

             h ->
               {:ok, ip} = :inet.parse_address(String.to_charlist(h))
               ip
           end

         {ip, String.to_integer(port)}
     end)
