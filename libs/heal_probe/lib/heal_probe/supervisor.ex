defmodule HealProbe.Supervisor do
  @moduledoc false
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    warn_if_vulnerable(HealProtocol.Runtime.check())

    children =
      [{HealProbe.Remedies, Keyword.get(opts, :remedies, [])}] ++ collection(opts)

    Supervisor.init(children, strategy: :one_for_one)
  end

  # The probe runs inside someone else's app: it warns, it never stops the app.
  @doc false
  def warn_if_vulnerable(:ok), do: :ok

  def warn_if_vulnerable({:vulnerable, version, floor}) do
    require Logger

    Logger.warning(
      "heals: this app runs on Erlang/OTP #{version}, which lacks security fixes; upgrade to #{floor} or later"
    )
  end

  # Without a patient the probe is just the allow-list (Phase 0 behaviour).
  defp collection(opts) do
    case Keyword.get(opts, :patient) do
      nil ->
        []

      patient ->
        [collector(opts), treatments(opts, patient), hooks(opts, patient)] ++
          vitals(opts, patient)
    end
  end

  # The executor and the link, rest_for_one: the executor's nonce store lives
  # as long as the link's session. An executor that restarts (with an empty
  # store) restarts the link too, so the link opens a new session and a step
  # issued for the old one is refused as a replay, whatever the clocks say.
  defp treatments(opts, patient) do
    Supervisor.child_spec(
      %{
        id: :treatments,
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [[executor(opts, patient)] ++ link(opts, patient), [strategy: :rest_for_one]]}
      },
      []
    )
  end

  defp collector(opts) do
    tuning =
      Keyword.take(opts, [
        :max_buffer,
        :max_buffer_bytes,
        :batch_size,
        :flush_ms,
        :fingerprint_limit,
        :fingerprint_window_ms
      ])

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
      nil ->
        []

      healer ->
        [
          {HealProbe.Link,
           [healer: healer, patient: patient, tls: Keyword.get(opts, :tls)] ++
             Keyword.take(opts, [:max_pending, :max_pending_bytes, :insecure_loopback])}
        ]
    end
  end

  defp executor(opts, patient) do
    {HealProbe.Executor,
     [patient: patient] ++
       Keyword.take(opts, [
         :healer_keys,
         :kill_switch,
         :max_treatments_per_minute,
         :run_timeout_ms
       ])}
  end

  defp vitals(opts, patient) do
    case Keyword.get(opts, :vitals, []) do
      [] ->
        []

      vitals ->
        [
          {HealProbe.Vitals,
           [patient: patient, vitals: vitals] ++ Keyword.take(opts, [:vitals_ms])}
        ]
    end
  end

  defp hooks(opts, patient),
    do: {HealProbe.Hooks, patient: patient, telemetry: Keyword.get(opts, :telemetry, [])}
end
