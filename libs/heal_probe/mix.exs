defmodule HealProbe.MixProject do
  use Mix.Project

  def project do
    [
      app: :heal_probe,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_coverage: [summary: [threshold: 95]],
      description: "The thin heals probe embedded in a patient application."
    ]
  end

  # A library: the patient starts it in its own supervision tree.
  def application do
    [extra_applications: [:logger]]
  end

  # The probe ships inside customers' applications. Every dependency here is
  # one they inherit, so keep this list as short as it is.
  defp deps do
    [
      {:heal_core, path: "../heal_core"},
      {:heal_protocol, path: "../heal_protocol"},
      {:mint, "~> 1.9"},
      {:grpc_server, "~> 1.1", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end
end
