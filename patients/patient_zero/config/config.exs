import Config

# Background traffic makes faults visible in a running node. Tests drive the
# app directly, so it's off there.
config :patient_zero, traffic: config_env() != :test
