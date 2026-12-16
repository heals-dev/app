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
          # Test support: the eval harness and its fake probe.
          ~r/^Healer\.Evals/,
          # The Legion trial (dev and test only, not in the release): it runs
          # only against a real model, in the opt-in evals (test/evals).
          ~r/^Healer\.Agents\.Legion/,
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
      # Phase 3 agents (Healer.Agents, docs/25-agents.md): read-only tools as
      # Jido actions, models through jido_ai's req_llm. Off unless configured.
      {:jido_action, "~> 2.4"},
      {:jido_ai, "~> 2.4"},
      # The Legion trial (A4): a Diagnostician that writes sandboxed Elixir
      # against read-only bindings. Not in the release until it wins.
      {:legion, "~> 0.7.0", only: [:dev, :test]},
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
        # inets: loaded only, for the heals CLI the image also carries.
        applications: [healer: :permanent, inets: :load],
        strip_beams: true,
        steps: [:assemble, &otp_version/1, &no_cookie_argument/1]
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

  # bin/healer passes the cookie as --cookie to every node it starts, so
  # `ps` shows it to anyone on the host. The flag is taken out (each node
  # reads the cookie file rel/env.sh.eex makes instead), and so is the
  # cookie made at build time. A script this doesn't recognise stops the
  # build rather than ship the flag.
  defp no_cookie_argument(release) do
    bin = Path.join([release.path, "bin", to_string(release.name)])

    script =
      bin
      |> File.read!()
      |> String.replace(~r/^[ \t]*--cookie "\$RELEASE_COOKIE" \\\n/m, "")
      |> String.replace(~s(--hidden --cookie "$RELEASE_COOKIE"), "--hidden")

    if script =~ "--cookie", do: Mix.raise("#{bin} still passes --cookie")
    File.write!(bin, script)
    File.rm_rf!(Path.join([release.path, "releases", "COOKIE"]))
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
