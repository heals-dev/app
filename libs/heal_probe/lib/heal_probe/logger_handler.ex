defmodule HealProbe.LoggerHandler do
  @moduledoc """
  An Erlang `:logger` handler that passes OTP crash and supervisor reports to
  the collector.

  Elixir drops OTP's SASL reports (which include "supervisor gave up") at
  the primary filter unless `handle_sasl_reports` is on. `install/1` turns
  them on for every handler and adds a filter to the console handler so it
  still drops them: the app's console looks exactly as before. `uninstall/1`
  restores the original settings.

  The handler only casts; it never logs, so it can't loop.
  """

  @id :heal_probe

  @type restore :: %{sasl_was: boolean() | :unknown}

  @doc "Adds the handler and enables SASL reports for it."
  @spec install(String.t()) :: {:ok, restore()} | {:error, term()}
  def install(patient) do
    restore = %{sasl_was: enable_sasl()}

    case :logger.add_handler(@id, __MODULE__, %{level: :all, config: %{patient: patient}}) do
      :ok -> {:ok, restore}
      {:error, {:already_exist, @id}} -> {:ok, restore}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Removes the handler and restores SASL settings."
  @spec uninstall(restore()) :: :ok
  def uninstall(%{sasl_was: was}) do
    _ = :logger.remove_handler(@id)
    if was == false, do: restore_sasl()
    :ok
  end

  @doc false
  def log(event, %{config: %{patient: patient}}) do
    case HealProbe.Signals.from_log_event(event, patient) do
      {:ok, signal} -> HealProbe.Collector.push(signal)
      _ -> :ok
    end
  end

  # Elixir's primary translator filter decides whether SASL reports pass.
  defp enable_sasl do
    with {:ok, %{filters: filters}} <- {:ok, :logger.get_primary_config()},
         {fun, %{sasl: was} = cfg} <- Keyword.get(filters, :logger_translator) do
      if was == false do
        :ok = :logger.remove_primary_filter(:logger_translator)
        :ok = :logger.add_primary_filter(:logger_translator, {fun, %{cfg | sasl: true}})

        _ =
          :logger.add_handler_filter(
            :default,
            :heal_probe_hide_sasl,
            {&:logger_filters.domain/2, {:stop, :sub, [:otp, :sasl]}}
          )
      end

      was
    else
      _ -> :unknown
    end
  end

  defp restore_sasl do
    with {fun, cfg} <- Keyword.get(:logger.get_primary_config().filters, :logger_translator) do
      :ok = :logger.remove_primary_filter(:logger_translator)
      :ok = :logger.add_primary_filter(:logger_translator, {fun, %{cfg | sasl: false}})
    end

    _ = :logger.remove_handler_filter(:default, :heal_probe_hide_sasl)
    :ok
  end
end
