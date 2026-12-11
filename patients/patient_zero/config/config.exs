import Config

# Background traffic makes faults visible in a running node. Tests drive the
# app directly, so it's off there.
config :patient_zero, traffic: config_env() != :test

# The healer the probe streams signals to. Dev only; tests run without one.
config :patient_zero, healer: if(config_env() == :dev, do: "127.0.0.1:7443")

# Plaintext to the local dev healer is an explicit opt-in (no TLS in the demo).
config :patient_zero, insecure_loopback: config_env() == :dev

# The healer keys this probe trusts for treatments (dev: written by the healer).
config :patient_zero,
  healer_keys:
    if(config_env() == :dev,
      do: [Path.expand("../../../tools/dev/keys/healer.pub.json", __DIR__)],
      else: []
    )
