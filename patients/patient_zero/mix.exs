defmodule PatientZero.MixProject do
  use Mix.Project

  def project do
    [
      app: :patient_zero,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "afaik's playground patient: a small app with switches to inject faults."
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {PatientZero.Application, []}]
  end

  # Patients depend on the probe, never on the healer (ADR-0003).
  defp deps do
    [
      {:heal_probe, path: "../../libs/heal_probe"},
      {:telemetry, "~> 1.3"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
