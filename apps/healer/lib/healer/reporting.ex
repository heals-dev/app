# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Healer.Reporting do
  @moduledoc """
  Connects the reporter to the healer. Off unless `config :healer, :reporting`
  lists at least one enabled sink. The healer's decisions never wait for it.

  It listens to the healer's own telemetry events, so the healer's code is not
  changed: the events are the same ones the healer already emits.
  """

  alias Healer.Reporting.{Mapper, Server}

  @handler_id "healer-reporting"
  @events [
    [:healer, :incident, :opened],
    [:healer, :incident, :updated],
    [:healer, :incident, :closed],
    [:healer, :treatment, :finished],
    [:healer, :treatment, :ended]
  ]

  @doc """
  The reporter's settings, read from the `HEALS_REPORTING_*` environment
  variables. They are separate from the approval channels (`HEALS_APPROVAL_*`,
  `Healer.Approvals`): a reporter webhook never reuses an approval webhook's
  address, secret or sender.

  A sink is on when its path (or URL) is set. Each sink has its own detail
  level, `HEALS_REPORTING_<SINK>_DETAIL` (`none`, `stack` or `full`; default
  `stack`).

    * `HEALS_REPORTING_JSONL_PATH`, `HEALS_REPORTING_JSONL_DETAIL`
    * `HEALS_REPORTING_METRICS_PATH`, `HEALS_REPORTING_METRICS_DETAIL`
    * `HEALS_REPORTING_RSS_PATH`, `HEALS_REPORTING_RSS_DETAIL`
    * `HEALS_REPORTING_OSV_DIR`, `HEALS_REPORTING_OSV_DETAIL`
    * `HEALS_REPORTING_WEBHOOK_URL`, `HEALS_REPORTING_WEBHOOK_SIGNING_KEY` (a key file, signs with the install's enrolment key),
      `HEALS_REPORTING_WEBHOOK_SECRET`,
      `HEALS_REPORTING_WEBHOOK_DETAIL`, `HEALS_REPORTING_WEBHOOK_ALLOW_HTTP`
  """
  @spec settings(map()) :: [map()]
  def settings(env \\ System.get_env()) do
    [
      sink(env, "JSONL", Reporter.Sink.JSONL, fn env -> path(env, "JSONL_PATH") end),
      sink(env, "METRICS", Reporter.Sink.Metrics, fn env -> path(env, "METRICS_PATH") end),
      sink(env, "RSS", Reporter.Sink.RSS, fn env -> path(env, "RSS_PATH") end),
      sink(env, "OSV", Reporter.Sink.OSV, fn env -> dir(env) end),
      sink(env, "WEBHOOK", Reporter.Sink.Webhook, &webhook_opts/1)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp sink(env, name, module, opts_fun) do
    case opts_fun.(env) do
      nil ->
        nil

      opts ->
        %{module: module, enabled: true, detail: detail(env, name), opts: opts}
    end
  end

  defp detail(env, name) do
    case env["HEALS_REPORTING_#{name}_DETAIL"] do
      nil ->
        :stack

      "none" ->
        :none

      "stack" ->
        :stack

      "full" ->
        :full

      other ->
        raise ArgumentError,
              "HEALS_REPORTING_#{name}_DETAIL must be none, stack or full, not #{inspect(other)}"
    end
  end

  defp path(env, key) do
    case env["HEALS_REPORTING_" <> key] do
      nil -> nil
      "" -> nil
      value -> %{path: value}
    end
  end

  defp dir(env) do
    case env["HEALS_REPORTING_OSV_DIR"] do
      nil -> nil
      "" -> nil
      value -> %{dir: value}
    end
  end

  defp webhook_opts(env) do
    case env["HEALS_REPORTING_WEBHOOK_URL"] do
      nil ->
        nil

      "" ->
        nil

      url ->
        %{
          url: url,
          secret: env["HEALS_REPORTING_WEBHOOK_SECRET"],
          signing_key: blank_to_nil(env["HEALS_REPORTING_WEBHOOK_SIGNING_KEY"]),
          allow_http: env["HEALS_REPORTING_WEBHOOK_ALLOW_HTTP"] == "true"
        }
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  @doc "Whether any reporter sink is switched on in the environment."
  @spec enabled?() :: boolean()
  def enabled?, do: settings() != []

  @doc "The child spec for the supervisor: the server, when enabled, else nothing."
  @spec children() :: [Supervisor.child_spec()]
  def children do
    case settings() do
      [] -> []
      sinks -> [{Server, sinks: sinks}]
    end
  end

  @doc "Attaches the telemetry handler. Call once, after the server has started."
  def attach do
    :telemetry.detach(@handler_id)
    :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, nil)
  end

  @doc false
  def handle_event([:healer, :incident, event], _m, %{incident: incident}, _cfg) do
    Server.send_record(Mapper.incident(incident, event, DateTime.utc_now()))
  end

  def handle_event([:healer, :treatment, _state], _m, %{treatment: treatment}, _cfg) do
    Server.send_record(Mapper.treatment(treatment, DateTime.utc_now()))
  end
end
