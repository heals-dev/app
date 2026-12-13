defmodule Healer.MixProject do
  use Mix.Project

  def project do
    [
      app: :healer,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      aliases: aliases(),
      releases: releases(),
      test_coverage: [
        summary: [threshold: 95],
        ignore_modules: [
          Healer.DataCase,
          Healer.TestPKI,
          Healer.LearningFixtures,
          Healer.ApprovalFixtures,
          Healer.FakeIdP,
          Healer.FakeIdP.Endpoint,
          ~r/^Healer\.TestRemedies/,
          ~r/^Opentelemetry\.Proto\./
        ]
      ],
      description: "The heals healer: ingest, triage, incidents, healing and learning."
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto], mod: {Healer.Application, []}]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # The healer never ships inside a patient (ADR-0003); patients never depend on it.
  defp deps do
    [
      {:heal_core, path: "../../libs/heal_core"},
      {:heal_protocol, path: "../../libs/heal_protocol"},
      {:heal_probe, path: "../../libs/heal_probe", only: :test},
      {:x509, "~> 0.8", only: :test},
      {:grpc_server, "~> 1.1"},
      {:grpc, "~> 1.1"},
      {:mint, "~> 1.9"},
      {:ecto_sql, "~> 3.12"},
      {:postgrex, "~> 0.19"},
      {:jason, "~> 1.4"},
      {:bandit, "~> 1.6"},
      {:plug, "~> 1.16"},
      {:telemetry, "~> 1.3"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end

  # `MIX_ENV=prod mix release healer` (deploy/healer/Dockerfile): config is
  # read at boot from the environment (config/runtime.exs); migrations run
  # with `bin/healer eval 'Healer.Release.migrate()'`.
  defp releases do
    [
      healer: [
        include_executables_for: [:unix],
        applications: [healer: :permanent],
        strip_beams: true,
        steps: [:assemble, &otp_version/1]
      ]
    ]
  end

  # The healer refuses an OTP without known security fixes, and reads the
  # full OTP version (28.5.0.10, not just 28) from
  # releases/<major>/OTP_VERSION under its root (HealProtocol.Runtime),
  # which a release doesn't copy on its own.
  defp otp_version(release) do
    major = System.otp_release()
    file = Path.join(["releases", major, "OTP_VERSION"])
    target = Path.join(release.path, file)
    File.mkdir_p!(Path.dirname(target))
    File.cp!(Path.join(:code.root_dir(), file), target)
    release
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
