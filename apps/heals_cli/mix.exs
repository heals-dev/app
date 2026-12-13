defmodule HealsCli.MixProject do
  use Mix.Project

  def project do
    [
      app: :heals_cli,
      version: version(),
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      escript: [main_module: Heals.CLI, name: "heals"],
      test_coverage: [summary: [threshold: 95]],
      description: "heals: the operator's CLI for approvals, against a healer's approvals API."
    ]
  end

  # The release this CLI is built for: HEALS_VERSION (the release tag,
  # with or without its v: deploy/healer/Dockerfile), else 0.1.0. heals
  # init names the chart and images by it.
  defp version do
    v = String.trim_leading(System.get_env("HEALS_VERSION", ""), "v")

    case Version.parse(v) do
      {:ok, _} -> v
      :error -> "0.1.0"
    end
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
