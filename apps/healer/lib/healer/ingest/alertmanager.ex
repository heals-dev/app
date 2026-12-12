defmodule Healer.Ingest.Alertmanager do
  @moduledoc """
  Turns an Alertmanager webhook payload (version 4) into signals.

  Opt-in, like the probes: only alerts with a `heals_patient` label count
  (Prometheus label names can't hold dots or slashes). Everything else is
  skipped and counted.

  | Alert | Signal |
  |-------|--------|
  | `alertname` | source |
  | `heals_subject` label, if any | subject |
  | `heals_kind` label (a signal kind), default `vital` | kind |
  | `severity` label | severity: `critical`/`page` → critical, `error` → error, `warning`, `info`; default warning |
  | labels and annotations | data (values cut to 200 bytes) |

  Only firing alerts become signals; resolved ones are skipped (an incident
  closes on its own when its signals stop). Alertmanager re-sends a firing
  alert every few minutes. The signal id is the alert's fingerprint plus its
  start time, so re-sends are stored once.
  """

  alias HealCore.Signal
  alias Healer.LogText

  @value_limit 200

  @doc "Signals for the firing, labelled alerts, and how many alerts were skipped."
  @spec to_signals(map()) :: {[Signal.t()], non_neg_integer()}
  def to_signals(%{"alerts" => alerts}) when is_list(alerts) do
    Enum.reduce(alerts, {[], 0}, fn alert, {signals, skipped} ->
      case to_signal(alert) do
        {:ok, s} -> {[s | signals], skipped}
        _ -> {signals, skipped + 1}
      end
    end)
    |> then(fn {signals, skipped} -> {Enum.reverse(signals), skipped} end)
  end

  def to_signals(_payload), do: {[], 0}

  defp to_signal(
         %{"status" => "firing", "labels" => %{"heals_patient" => patient} = labels} = alert
       )
       when is_binary(patient) and patient != "" do
    with {:ok, kind} <- kind(labels["heals_kind"]),
         {:ok, at} <- time(alert["startsAt"]) do
      # Copied: Jason's strings are slices of the request body, and the
      # patient may name a bucket before Triage copies the signal.
      Signal.new(%{
        id: id(alert, labels),
        patient: :binary.copy(patient),
        kind: kind,
        source: labels["alertname"] || "unnamed",
        subject: blank_to_nil(labels["heals_subject"]),
        severity: severity(labels["severity"]),
        at: at,
        data: %{
          "labels" => short(Map.drop(labels, ["heals_patient", "heals_kind", "heals_subject"])),
          "annotations" => short(Map.get(alert, "annotations", %{})),
          "alertmanager_fingerprint" => fingerprint(alert)
        }
      })
    end
  end

  defp to_signal(_alert), do: :skip

  defp kind(nil), do: {:ok, :vital}

  defp kind(name) do
    case Enum.find(Signal.kinds(), &(Atom.to_string(&1) == name)) do
      nil -> :skip
      kind -> {:ok, kind}
    end
  end

  defp severity(s) when s in ["critical", "page"], do: :critical
  defp severity("error"), do: :error
  defp severity("info"), do: :info
  defp severity(_), do: :warning

  defp time(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> :skip
    end
  end

  defp time(_), do: {:ok, DateTime.utc_now()}

  # Stable across re-sends of the same firing alert.
  defp id(alert, labels) do
    base = fingerprint(alert) || :erlang.phash2(labels) |> Integer.to_string()
    "am-" <> base <> "-" <> to_string(alert["startsAt"])
  end

  # Alertmanager's fingerprint is a string; anything else is ignored.
  defp fingerprint(%{"fingerprint" => fp}) when is_binary(fp), do: fp
  defp fingerprint(_alert), do: nil

  defp short(map) when is_map(map) do
    for {k, v} <- map,
        is_binary(k) and is_binary(v),
        into: %{},
        do: {k, LogText.cap(v, @value_limit)}
  end

  defp short(_), do: %{}

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(v), do: v
end
