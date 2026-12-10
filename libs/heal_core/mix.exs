defmodule HealCore.MixProject do
  use Mix.Project

  def project do
    [
      app: :heal_core,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_coverage: [summary: [threshold: 95]],
      description: "Shared types for heals: signals, remedies, treatments and verdicts."
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  # heal_core is embedded (through heal_probe) in every patient, so it has no
  # runtime dependencies. Keep it that way.
  defp deps do
    [
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end
end
