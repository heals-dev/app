defmodule HealProbe.TelemetryRules do
  @moduledoc """
  Turns selected `:telemetry` events into signals. Telemetry is chatty, so a
  rule only fires when its `when` function says the event is a symptom:

      telemetry: [
        %{event: [:my_app, :payment, :charge], when: &match?(%{result: :timeout}, &2), severity: :warning}
      ]

  `when` gets `(measurements, metadata)`. The signal's kind is `:telemetry`, its
  source the event name joined with dots. Only numbers, booleans, atoms and
  short strings from measurements and metadata are sent.

  Every event that matches makes a signal, but one rule's signals share one
  fingerprint, so `HealProbe.Collector` keeps at most 10 of them a second
  (the rest are counted as dropped) and a full buffer sheds them first: a
  user who repeats a symptom can't crowd out the patient's other signals.
  """

  alias HealCore.Signal

  @type rule :: %{
          required(:event) => [atom()],
          required(:when) => (map(), map() -> boolean()),
          optional(:severity) => Signal.severity()
        }

  @doc "Attaches one handler per rule. Returns the handler ids."
  @spec attach([rule()], String.t()) :: [term()]
  def attach(rules, patient) do
    for {rule, i} <- Enum.with_index(rules) do
      id = {__MODULE__, patient, i}

      :ok =
        :telemetry.attach(id, rule.event, &__MODULE__.handle/4, %{rule: rule, patient: patient})

      id
    end
  end

  @spec detach([term()]) :: :ok
  def detach(ids), do: Enum.each(ids, &:telemetry.detach/1)

  @doc false
  # :telemetry detaches a handler that raises, for good. One odd event (a
  # predicate with no matching clause, a missing key) must not turn the rule
  # off, so whatever the rule or the push does wrong is dropped here.
  def handle(event, measurements, metadata, %{rule: rule, patient: patient}) do
    if rule.when.(measurements, metadata) do
      case to_signal(event, measurements, metadata, rule, patient) do
        {:ok, signal} -> HealProbe.Collector.push(signal)
        # A matching event that makes no valid signal is counted as dropped.
        {:error, _} -> HealProbe.Collector.drop()
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc "The signal for one matching event."
  @spec to_signal([atom()], map(), map(), rule(), String.t()) ::
          {:ok, Signal.t()} | {:error, term()}
  def to_signal(event, measurements, metadata, rule, patient) do
    Signal.new(%{
      patient: patient,
      kind: :telemetry,
      source: Enum.map_join(event, ".", &Atom.to_string/1),
      severity: Map.get(rule, :severity, :warning),
      data: Map.merge(scalars(metadata), scalars(measurements))
    })
  end

  defp scalars(map) do
    Enum.reduce(map, %{}, fn {k, v}, acc ->
      case {scalar_key(k), scalar(v)} do
        {nil, _} -> acc
        {_, :skip} -> acc
        {key, val} -> Map.put(acc, key, val)
      end
    end)
  end

  defp scalar_key(k) when is_atom(k) or is_binary(k), do: to_string(k)
  defp scalar_key(_), do: nil

  defp scalar(v) when is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp scalar(v) when is_atom(v), do: Atom.to_string(v)
  defp scalar(v) when is_binary(v) and byte_size(v) <= 100, do: v
  defp scalar(_), do: :skip
end
