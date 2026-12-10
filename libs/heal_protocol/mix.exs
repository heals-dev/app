defmodule HealProtocol.MixProject do
  use Mix.Project

  def project do
    [
      app: :heal_protocol,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_coverage: [summary: [threshold: 95], ignore_modules: [~r/^Heals\.V1\./]],
      description:
        "heals probe protocol v1 for Elixir: generated messages, conversions, signing and admission checks."
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto, :ssl]]
  end

  defp deps do
    [
      {:heal_core, path: "../heal_core"},
      {:protobuf, "~> 0.15"},
      {:grpc, "~> 1.1"},
      {:jason, "~> 1.4"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end
end
