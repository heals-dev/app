# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # The library starts nothing by itself. The container sets REPORTER_SERVICE=1
    # to run the service: settings are read from the environment and checked here.
    children =
      if System.get_env("REPORTER_SERVICE") == "1" do
        case Reporter.Service.settings(System.get_env()) do
          {:ok, settings} ->
            [{Reporter.Service, settings}, {Reporter.HTTP, settings}]

          {:error, reason} ->
            raise "reporter settings are invalid: #{inspect(reason)}"
        end
      else
        []
      end

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Reporter.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
