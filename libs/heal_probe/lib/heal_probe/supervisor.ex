defmodule HealProbe.Supervisor do
  @moduledoc false
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    children =
      [{HealProbe.Remedies, Keyword.get(opts, :remedies, [])}] ++ collection(opts)

    Supervisor.init(children, strategy: :one_for_one)
  end

  # Without a patient the probe is just the allow-list (Phase 0 behaviour).
  defp collection(opts) do
    case Keyword.get(opts, :patient) do
      nil -> []
      patient -> [collector(opts)] ++ link(opts, patient) ++ [hooks(opts, patient)]
    end
  end

  defp collector(opts) do
    tuning = Keyword.take(opts, [:max_buffer, :batch_size, :flush_ms])
    {HealProbe.Collector, Keyword.put(tuning, :sink, sink(opts))}
  end

  defp sink(opts) do
    cond do
      sink = Keyword.get(opts, :sink) -> sink
      Keyword.get(opts, :healer) -> &HealProbe.Link.send_batch/2
      true -> fn _signals, _dropped -> :ok end
    end
  end

  defp link(opts, patient) do
    case Keyword.get(opts, :healer) do
      nil -> []
      healer -> [{HealProbe.Link, healer: healer, patient: patient, tls: Keyword.get(opts, :tls)}]
    end
  end

  defp hooks(opts, patient),
    do: {HealProbe.Hooks, patient: patient, telemetry: Keyword.get(opts, :telemetry, [])}
end
