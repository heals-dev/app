defmodule HealProbe.Signals do
  @moduledoc """
  Turns OTP log events into `HealCore.Signal`s. Pure, so every mapping is
  testable with recorded events.

  | Event | Signal |
  |-------|--------|
  | `{:supervisor, :child_terminated}` | `:crash`, source = the child id, subject = the supervisor; not for a temporary child shut down or killed on purpose |
  | `{:supervisor, :shutdown}`, reason `:reached_max_restart_intensity` | `:supervisor_gave_up`, source = the supervisor, severity `:critical` |

  Everything else is ignored. Of a crash reason only its type leaves the app:
  the exception module (`"RuntimeError"`) or the leading atom tag
  (`"badarg"`, `"bad_return_value"`), never the rest of the term or an
  exception message, which can quote process state, arguments or returned
  values. Crash reports also carry process state and the last message, which
  can hold secrets, and those are never read here.
  """

  alias HealCore.Signal
  alias HealProbe.Clean

  @reason_limit 200

  @doc "A signal for `event`, or `:ignore`."
  @spec from_log_event(:logger.log_event(), String.t()) :: {:ok, Signal.t()} | :ignore
  def from_log_event(%{msg: {:report, report}} = event, patient) do
    report = normalize(report)
    at = event_time(event)

    case report[:label] do
      {:supervisor, :child_terminated} -> child_terminated(report[:report], patient, at)
      {:supervisor, :shutdown} -> shutdown(report[:report], patient, at)
      _ -> :ignore
    end
  end

  def from_log_event(_event, _patient), do: :ignore

  defp child_terminated(r, patient, at) when is_list(r) do
    offender = Keyword.get(r, :offender, [])

    if stopped_on_purpose?(offender, Keyword.get(r, :reason)) do
      :ignore
    else
      crash(r, offender, patient, at)
    end
  end

  defp child_terminated(_r, _patient, _at), do: :ignore

  # A temporary child (a Task, for example) that was shut down or killed on
  # purpose, such as a caller giving up on a slow task. Nothing is broken and
  # nothing will restart it; real exceptions still count.
  defp stopped_on_purpose?(offender, reason) do
    Keyword.get(offender, :restart_type) == :temporary and
      (reason in [:killed, :shutdown] or match?({:shutdown, _}, reason))
  end

  defp crash(r, offender, patient, at) do
    Signal.new(%{
      patient: patient,
      kind: :crash,
      source: name(Keyword.get(offender, :id)),
      subject: name(supervisor(r)),
      severity: :error,
      at: at,
      data: %{reason: short(Keyword.get(r, :reason))}
    })
  end

  defp shutdown(r, patient, at) when is_list(r) do
    if Keyword.get(r, :reason) == :reached_max_restart_intensity do
      offender = Keyword.get(r, :offender, [])

      Signal.new(%{
        patient: patient,
        kind: :supervisor_gave_up,
        source: name(supervisor(r)),
        severity: :critical,
        at: at,
        data: %{
          reason: "reached_max_restart_intensity",
          last_child: name(Keyword.get(offender, :id))
        }
      })
    else
      :ignore
    end
  end

  defp shutdown(_r, _patient, _at), do: :ignore

  defp normalize(report) when is_map(report), do: report

  defp normalize(report) when is_list(report),
    do: Map.new(Enum.filter(report, &match?({_, _}, &1)))

  defp normalize(_), do: %{}

  defp supervisor(r) do
    case Keyword.get(r, :supervisor) do
      {:local, name} -> name
      {:global, name} -> name
      {:via, _, name} -> name
      other -> other
    end
  end

  # A stable name for fingerprints. Pids and refs change on every restart, so
  # they never become part of a name.
  # Dynamic children all have the id :undefined.
  defp name(:undefined), do: "unnamed"
  defp name(atom) when is_atom(atom) and not is_nil(atom), do: Atom.to_string(atom)
  defp name(binary) when is_binary(binary) and binary != "", do: binary
  defp name(other) when is_pid(other) or is_reference(other) or is_nil(other), do: "unnamed"
  defp name(other), do: other |> inspect(limit: 5) |> Clean.text(100)

  # Only the type of a reason: data terms and exception messages can quote
  # process state or secrets, so they never leave the app. Nested reasons such
  # as {{:badmatch, value}, stacktrace} are unwrapped to their leading tag.
  defp short(reason), do: reason |> tag(3) |> limit()

  defp tag(%{__exception__: true, __struct__: module}, _depth), do: inspect(module)
  defp tag(reason, _depth) when is_atom(reason) and not is_nil(reason), do: Atom.to_string(reason)

  defp tag(reason, depth) when is_tuple(reason) and tuple_size(reason) > 0 and depth > 0,
    do: tag(elem(reason, 0), depth - 1)

  defp tag(_reason, _depth), do: "other"

  defp limit(s), do: Clean.text(s, @reason_limit)

  defp event_time(%{meta: %{time: us}}) when is_integer(us),
    do: DateTime.from_unix!(us, :microsecond)

  defp event_time(_), do: DateTime.utc_now()
end
