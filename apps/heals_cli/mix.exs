defmodule HealsCli.MixProject do
  use Mix.Project

  def project do
    [
      app: :heals_cli,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      escript: [main_module: Heals.CLI, name: "heals"],
      test_coverage: [summary: [threshold: 95]],
      description: "heals: the operator's CLI for approvals, against a healer's approvals API."
    ]
  end

  def application, do: [extra_applications: [:logger, :inets, :ssl, :public_key, :crypto]]

  # Nothing at run time beyond OTP and Elixir: an operator builds and runs
  # it anywhere Erlang runs, air-gapped included.
  defp deps do
    [
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end
end
