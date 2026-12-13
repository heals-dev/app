defmodule PatientZero.MixProject do
  use Mix.Project

  def project do
    [
      app: :patient_zero,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      test_coverage: [summary: [threshold: 95]],
      releases: releases(),
      description: "The heals playground patient: a small app with switches to inject faults."
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {PatientZero.Application, []}]
  end

  # `MIX_ENV=prod mix release` (deploy/patient-zero/Dockerfile): it links to
  # a healer from the environment at boot (config/runtime.exs).
  defp releases do
    [
      patient_zero: [
        include_executables_for: [:unix],
        strip_beams: true,
        steps: [:assemble, &otp_version/1]
      ]
    ]
  end

  # The probe warns about an OTP without known security fixes, and reads the
  # full OTP version from releases/<major>/OTP_VERSION under its root
  # (HealProtocol.Runtime), which a release doesn't copy on its own.
  defp otp_version(release) do
    file = Path.join(["releases", System.otp_release(), "OTP_VERSION"])
    target = Path.join(release.path, file)
    File.mkdir_p!(Path.dirname(target))
    File.cp!(Path.join(:code.root_dir(), file), target)
    release
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Patients depend on the probe, never on the healer (ADR-0003).
  defp deps do
    [
      {:heal_probe, path: "../../libs/heal_probe"},
      {:telemetry, "~> 1.3"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end
end
