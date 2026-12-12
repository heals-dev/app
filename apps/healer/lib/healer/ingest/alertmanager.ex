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
  alias Healer.FairShare
  alias Healer.Ingest.Limits
  alias Healer.LogText

  @value_limit 200

  # split/2: one alert's own bounds, the values all patients' alerts share
  # (Healer.FairShare: twice this at most), and the patient names a sender
  # for any patient may have shares of their own in one notification.
  @max_depth 32
  @max_alert_values 10_000
  @values_cap 50_000
  @max_names 1_000

  @typedoc "What `split/2` made of a notification."
  @type split :: %{
          signals: [Signal.t()],
          skipped: non_neg_integer(),
          malformed: non_neg_integer(),
          refused: non_neg_integer(),
          left_out: %{optional(String.t() | :others) => pos_integer()}
        }

  @doc """
  A notification's signals, alert by alert, from its JSON text, so that a
  notification an Alertmanager shared by several patients sends (its route
  needn't group by `heals_patient`) is split by each alert's patient, and one
  patient's alerts can't get the others' refused:

    * Each alert is checked (at most #{@max_depth} levels and
      #{@max_alert_values} values) and decoded on its own. One past a bound,
      not JSON, or whose fields have the wrong type is left out and counted
      (`malformed`); the rest are kept.
    * An alert for a patient not in `patients` (the sender's grant) is
      refused and counted (`refused`), before it costs anything else.
    * The alerts kept hold at most #{@values_cap} values, shared between
      patients by `Healer.FairShare` (twice that in all): past it, an alert
      of a patient already holding its fair share is left out and counted
      per patient (`left_out`), so one patient's flood leaves the others
      theirs. Past #{@max_names} names (a sender for any patient), further
      names share one part, `:others`.
    * Alerts without a `heals_patient` label, resolved ones and those of an
      unknown kind are skipped (`skipped`), as in `to_signals/1`.

  Only the last `alerts` member of the top-level object is read; nothing
  else in the notification is decoded. `:error` when the text isn't a JSON
  object whose `alerts`, if it has one, is well formed.
  """
  @spec split(binary(), :any | [String.t()]) :: {:ok, split()} | :error
  def split(body, patients) do
    init = %{
      signals: [],
      skipped: 0,
      malformed: 0,
      refused: 0,
      left_out: %{},
      held: %{},
      total: 0
    }

    case each_alert(body, init, &take(&1, &2, patients)) do
      :error ->
        :error

      acc ->
        {:ok, acc |> Map.drop([:held, :total]) |> Map.update!(:signals, &Enum.reverse/1)}
    end
  end

  defp take(json, acc, patients) do
    with {:ok, cost} <- Limits.json_values(json, @max_depth, @max_alert_values),
         {:ok, %{} = alert} <- Jason.decode(json) do
      case part(alert, patients, acc) do
        :none -> %{acc | skipped: acc.skipped + 1}
        :not_allowed -> %{acc | refused: acc.refused + 1}
        part -> keep(alert, part, cost, acc)
      end
    else
      _ -> %{acc | malformed: acc.malformed + 1}
    end
  end

  defp keep(alert, part, cost, acc) do
    mine = Map.get(acc.held, part, 0)

    if FairShare.admit?(acc.total, @values_cap, mine, map_size(acc.held)) do
      case convert(alert) do
        {:ok, s} ->
          %{
            acc
            | signals: [s | acc.signals],
              held: Map.put(acc.held, part, mine + cost),
              total: acc.total + cost
          }

        :skip ->
          %{acc | skipped: acc.skipped + 1}

        :malformed ->
          %{acc | malformed: acc.malformed + 1}
      end
    else
      %{acc | left_out: Map.update(acc.left_out, part, 1, &(&1 + 1))}
    end
  end

  # A field of the wrong type is this alert's fault only.
  defp convert(alert) do
    case to_signal(alert) do
      {:ok, s} -> {:ok, s}
      _ -> :skip
    end
  rescue
    _ -> :malformed
  end

  defp part(%{"status" => "firing", "labels" => %{"heals_patient" => name}}, patients, acc)
       when is_binary(name) and name != "" do
    cond do
      is_list(patients) and name not in patients -> :not_allowed
      Map.has_key?(acc.held, name) or Map.has_key?(acc.left_out, name) -> name
      map_size(acc.held) + map_size(acc.left_out) >= @max_names -> :others
      true -> name
    end
  end

  defp part(_alert, _patients, _acc), do: :none

  # Calls fun on the JSON text of each item of the top-level object's last
  # "alerts" array, in order, without decoding anything else.
  defp each_alert(body, acc, fun) do
    with <<?{, rest::binary>> <- ws(body),
         {:ok, alerts} <- members(ws(rest), nil, true) do
      items(alerts, acc, fun)
    else
      _ -> :error
    end
  end

  defp members(<<?}, _::binary>>, found, true), do: {:ok, found}

  defp members(<<?", _::binary>> = text, found, _first) do
    with {:ok, key, rest} <- value(text),
         <<?:, rest::binary>> <- ws(rest),
         {:ok, value, rest} <- value(ws(rest)) do
      found = if Jason.decode(key) == {:ok, "alerts"}, do: value, else: found

      case ws(rest) do
        <<?,, rest::binary>> -> members(ws(rest), found, false)
        <<?}, _::binary>> -> {:ok, found}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp members(_text, _found, _first), do: :error

  defp items(<<?[, rest::binary>>, acc, fun) do
    case ws(rest) do
      <<?], _::binary>> -> acc
      rest -> item(rest, acc, fun)
    end
  end

  # No alerts, or not an array: nothing to read, as in to_signals/1.
  defp items(_other, acc, _fun), do: acc

  defp item(text, acc, fun) do
    with {:ok, json, rest} <- value(text) do
      acc = fun.(json, acc)

      case ws(rest) do
        <<?,, rest::binary>> -> item(ws(rest), acc, fun)
        <<?], _::binary>> -> acc
        _ -> :error
      end
    end
  end

  # The JSON value text starts with, as a slice of it, and what follows.
  # Only its extent is found here: an alert is checked and decoded on its own.
  defp value(text) do
    with {:ok, rest} <- skip(text),
         do: {:ok, binary_part(text, 0, byte_size(text) - byte_size(rest)), rest}
  end

  @ws [?\s, ?\t, ?\r, ?\n]
  @stop [?,, ?}, ?], ?:, ?", ?{, ?[ | @ws]

  defp ws(<<c, rest::binary>>) when c in @ws, do: ws(rest)
  defp ws(text), do: text

  defp skip(<<?", rest::binary>>), do: string(rest)
  defp skip(<<c, rest::binary>>) when c in [?{, ?[], do: nested(rest, 1)
  defp skip(<<c, _::binary>> = text) when c not in @stop, do: scalar(text)
  defp skip(_text), do: :error

  defp scalar(<<c, rest::binary>>) when c not in @stop, do: scalar(rest)
  defp scalar(rest), do: {:ok, rest}

  defp string(<<?\\, _, rest::binary>>), do: string(rest)
  defp string(<<?", rest::binary>>), do: {:ok, rest}
  defp string(<<_, rest::binary>>), do: string(rest)
  defp string(<<>>), do: :error

  defp nested(rest, 0), do: {:ok, rest}

  defp nested(<<?", rest::binary>>, depth) do
    with {:ok, rest} <- string(rest), do: nested(rest, depth)
  end

  defp nested(<<c, rest::binary>>, depth) when c in [?{, ?[], do: nested(rest, depth + 1)
  defp nested(<<c, rest::binary>>, depth) when c in [?}, ?]], do: nested(rest, depth - 1)
  defp nested(<<_, rest::binary>>, depth), do: nested(rest, depth)
  defp nested(<<>>, _depth), do: :error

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
