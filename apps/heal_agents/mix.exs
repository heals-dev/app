defmodule HealAgents.MixProject do
  use Mix.Project

  # The Phase 3 agents (docs/25-agents.md), apart from the healer so the
  # default healer carries none of their dependencies: only the
  # heals-healer-agents image (deploy/healer/Dockerfile, HEALS_AGENTS=1)
  # is built from here. The healer is a dependency, built in the same
  # environment (its test support too, in test), and its config is the
  # config: one `config :healer, :agents`, one runtime.exs.
  def project do
    [
      app: :heal_agents,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      config_path: "../healer/config/config.exs",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      aliases: aliases(),
      releases: releases(),
      test_coverage: [
        summary: [threshold: 95],
        ignore_modules: [
          # Test support: the eval harness and its fake probe.
          ~r/^HealAgents\.Evals/,
          # The Legion trial (dev and test only, not in the release): it runs
          # only against a real model, in the opt-in evals (test/evals).
          ~r/^HealAgents\.Legion/
        ]
      ],
      description: "The heals agents: diagnose and propose, never act."
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {HealAgents.Application, []}]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:healer, path: "../healer", env: Mix.env()},
      # Read-only tools as Jido actions, models through jido_ai's req_llm.
      {:jido_action, "~> 2.4"},
      {:jido_ai, "~> 2.4"},
      # The Legion trial (A4): a Diagnostician that writes sandboxed scripts
      # against read-only bindings. Not in the release until it wins.
      {:legion, "~> 0.7.0", only: [:dev, :test]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end

  # `MIX_ENV=prod mix release healer` here: the healer's release, with the
  # agents in it. Same name, entrypoint, runtime config and release steps
  # as apps/healer's (rel/release_steps.exs).
  Code.require_file("../healer/rel/release_steps.exs", __DIR__)

  defp releases do
    [
      healer: [
        include_executables_for: [:unix],
        applications: [healer: :permanent, heal_agents: :permanent, inets: :load],
        strip_beams: true,
        runtime_config_path: "../healer/config/runtime.exs",
        rel_templates_path: "../healer/rel",
        steps: [
          :assemble,
          &Healer.ReleaseSteps.otp_version/1,
          &Healer.ReleaseSteps.no_cookie_argument/1
        ]
      ]
    ]
  end

  defp aliases do
    [
      # The repo is the healer's: name it, or Ecto finds none in this app.
      test: ["ecto.create --quiet -r Healer.Repo", "ecto.migrate --quiet -r Healer.Repo", "test"]
    ]
  end
end
