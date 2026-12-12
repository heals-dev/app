defmodule HealProbe.LoggerHandler do
  @moduledoc """
  An Erlang `:logger` handler that passes OTP crash and supervisor reports to
  the collector.

  Supervisor reports (which include "supervisor gave up") are in OTP's SASL
  domain, and Elixir's primary translator filter drops them before any handler
  sees them unless `handle_sasl_reports` is on. The probe needs them, but they
  can carry process state, start arguments and messages, so it must not turn
  them on for the app's other handlers (a file, a log shipper, an error
  tracker), including handlers added later.

  So `install/1` changes no logger setting. It adds:

    * the `:heal_probe` handler, for every event that reaches handlers, except
      SASL reports;
    * a primary filter, `:heal_probe_sasl`. Primary filters run newest first, so
      it sees each event before the translator does. It passes SASL reports to
      the probe directly and always returns `:ignore`, so what every other
      handler receives is decided exactly as before.

  The probe sees each SASL report once, whether or not the app has
  `handle_sasl_reports` on. `uninstall/1` removes both; there is nothing else
  to restore.

  Neither the handler nor the filter logs, so they can't loop.
  """

  @id :heal_probe
  @filter :heal_probe_sasl

  @type restore :: %{installed: boolean()}

  @doc "Adds the handler and the filter that passes SASL reports to it."
  @spec install(String.t()) :: {:ok, restore()} | {:error, term()}
  def install(patient) do
    config = %{patient: patient}

    case :logger.add_handler(@id, __MODULE__, %{level: :all, config: config}) do
      :ok -> add_filter(config)
      {:error, {:already_exist, @id}} -> {:ok, %{installed: false}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp add_filter(config) do
    case :logger.add_primary_filter(@filter, {&__MODULE__.sasl/2, config}) do
      :ok ->
        {:ok, %{installed: true}}

      {:error, reason} ->
        _ = :logger.remove_handler(@id)
        {:error, reason}
    end
  end

  @doc "Removes the handler and the filter, if this install added them."
  @spec uninstall(restore()) :: :ok
  def uninstall(%{installed: true}) do
    _ = :logger.remove_primary_filter(@filter)
    _ = :logger.remove_handler(@id)
    :ok
  end

  def uninstall(_restore), do: :ok

  @doc false
  def log(event, %{config: config}) do
    if sasl?(event), do: :ok, else: push(event, config)
  end

  @doc false
  # The primary filter: SASL reports go to the probe, and every event goes on
  # unchanged to the filters and handlers after it.
  def sasl(event, config) do
    if sasl?(event), do: push(event, config)
    :ignore
  catch
    _, _ -> :ignore
  end

  defp push(event, %{patient: patient}) do
    case HealProbe.Signals.from_log_event(event, patient) do
      {:ok, signal} -> HealProbe.Collector.push(signal)
      :ignore -> :ok
      # A report the probe meant to send but couldn't make a signal of: lost,
      # so counted and reported as dropped, never silently.
      {:error, _} -> HealProbe.Collector.drop()
    end
  end

  # The domains Elixir's translator drops when `handle_sasl_reports` is off.
  defp sasl?(%{meta: %{domain: [:otp, :sasl | _]}}), do: true
  defp sasl?(%{meta: %{domain: [:supervisor_report | _]}}), do: true
  defp sasl?(_event), do: false
end
