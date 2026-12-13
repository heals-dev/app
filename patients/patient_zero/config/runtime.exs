import Config

# Linking to a healer from the environment, read at start (a release, the
# patient-zero image, or mix run; never in tests, which read it themselves).
# With none of these set, config.exs stands.
#
#   HEALS_HEALER        the healer's probe link, host:port (https://host:port too)
#   HEALS_PATIENT       the patient's name (default patient_zero); its certificate must name it
#   HEALS_TLS_CERT      heals init's probes/patient-<name>.crt  \
#   HEALS_TLS_KEY       probes/patient-<name>.key                > all three, or none
#   HEALS_TLS_CA        probes/ca.crt                           /
#   HEALS_HEALER_KEYS   probes/healer.pub.json (comma-separated paths); without it no treatment runs
if config_env() != :test do
  env = fn name ->
    case System.get_env(name) do
      nil -> nil
      value -> if String.trim(value) == "", do: nil, else: String.trim(value)
    end
  end

  if healer = env.("HEALS_HEALER") do
    address =
      healer
      |> String.replace_prefix("https://", "")
      |> String.trim_trailing("/")

    unless address =~ ~r/^[^\s\/:]+:\d+$|^\[[0-9A-Fa-f:.]+\]:\d+$/ do
      raise "HEALS_HEALER must be host:port (or https://host:port), got #{inspect(healer)}"
    end

    config :patient_zero, healer: address
  end

  if patient = env.("HEALS_PATIENT") do
    config :patient_zero, patient: patient
  end

  case Enum.map(["HEALS_TLS_CERT", "HEALS_TLS_KEY", "HEALS_TLS_CA"], env) do
    [nil, nil, nil] ->
      :ok

    [cert, key, ca] when is_binary(cert) and is_binary(key) and is_binary(ca) ->
      # With a certificate, never the plaintext dev link.
      config :patient_zero,
        tls: [certfile: cert, keyfile: key, cacertfile: ca],
        insecure_loopback: false

    _ ->
      raise "HEALS_TLS_CERT, HEALS_TLS_KEY and HEALS_TLS_CA: all three, or none"
  end

  if keys = env.("HEALS_HEALER_KEYS") do
    paths = keys |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    # Named, but not there: no treatment would run, so say so now.
    for p <- paths, not File.regular?(p) do
      raise "HEALS_HEALER_KEYS: no file #{p}"
    end

    config :patient_zero, healer_keys: paths
  end
end
