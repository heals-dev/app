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
  port: String.to_integer(System.get_env("PORT", "8080"))
