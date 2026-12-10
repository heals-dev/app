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
      description: "The heals playground patient: a small app with switches to inject faults."
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {PatientZero.Application, []}]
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
