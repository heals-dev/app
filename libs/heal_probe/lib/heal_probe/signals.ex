defmodule HealProbe.Signals do
  @moduledoc """
  Turns OTP log events into `HealCore.Signal`s. Pure, so every mapping is
  testable with recorded events.

  | Event | Signal |
  |-------|--------|
  | `{:supervisor, :child_terminated}` | `:crash`, source = the child id, subject = the supervisor; not for a temporary child shut down or killed on purpose |
  | `{:supervisor, :shutdown}`, reason `:reached_max_restart_intensity` | `:supervisor_gave_up`, source = the supervisor, severity `:critical` |

  Everything else is ignored. A name is an atom's text (`"Elixir.MyApp.Worker"`,
  `"worker"`); text (a binary child id, a binary `:global` or `:via` name) in
  double quotes (`"\"room-7\""`), so text can never give a module-named
  component's source; any other term as `inspect/1` writes it, with every
  pid, ref and port in it as `:unnamed`. An unnamed supervisor (`{pid,
  Module}` in OTP's reports) is named by its module; a bare pid, `nil` and
  `:undefined` (dynamic children) are `"unnamed"`.

  A child id or supervisor name may be text from
  the app's users: its control characters become U+FFFD and it is cut to 200
  bytes, so it always makes a signal (`HealCore.Signal` refuses 0x1F). A
  report that still makes no signal is counted as dropped
  (`HealProbe.Collector.drop/0`), never lost silently. Of a crash reason only its type leaves the app:
  the exception module (`"RuntimeError"`) or the leading atom tag
  (`"badarg"`, `"bad_return_value"`), never the rest of the term or an
  exception message, which can quote process state, arguments or returned
  values. Crash reports also carry process state and the last message, which
  can hold secrets, and those are never read here.
  """

  alias HealCore.Signal
  alias HealProbe.Clean

  @max_name 200
  # Of a term that is neither an atom nor text: the items of a collection
  # and the levels shown.
  @limit 5
  @max_depth 20
  @controls ~r/[\x00-\x1f\x7f]/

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
      # An unnamed supervisor reports itself as {pid, Module}: its module is
      # the stable part.
      {pid, module} when is_pid(pid) and is_atom(module) -> module
      other -> other
    end
  end

  # A stable name for fingerprints. Pids, refs and ports change on every
  # restart, so they never become part of a name: alone they are "unnamed",
  # inside another term they become :unnamed.
  #
  # A name is the atom's text ("Elixir.MyApp.Worker", "worker"), and text
  # (a binary id or :global/:via name, which may come from the app's users)
  # is always in double quotes ("\"room-7\""), so no text can name an atom:
  # an atom whose own text starts with a double quote is written as
  # inspect/1 writes it (:"\"x"). Any other term is written as inspect/1
  # writes it ("{:worker, 7}"), never starting with a double quote either.
  # Dynamic children all have the id :undefined.
  defp name(:undefined), do: "unnamed"
  defp name(nil), do: "unnamed"

  defp name(atom) when is_atom(atom) do
    case Atom.to_string(atom) do
      "\"" <> _ -> atom |> inspect() |> text()
      string -> text(string)
    end
  end

  defp name(binary) when is_binary(binary), do: "\"" <> text(binary, @max_name - 2) <> "\""
  defp name(other) when is_pid(other) or is_reference(other) or is_port(other), do: "unnamed"

  defp name(other),
    do: other |> scrub(@max_depth) |> inspect(limit: @limit, structs: false) |> Clean.text(100)

  # Pids, refs and ports anywhere in a term become :unnamed. Only what
  # inspect/1 shows is walked: @limit + 1 items of a collection (so it still
  # ends in "..." when there were more) and @max_depth levels.
  defp scrub(_term, 0), do: :etc
  defp scrub(t, _) when is_pid(t) or is_reference(t) or is_port(t), do: :unnamed

  defp scrub(t, d) when is_tuple(t),
    do: t |> Tuple.to_list() |> scrub_list(d - 1, @limit + 1) |> List.to_tuple()

  defp scrub(t, d) when is_list(t), do: scrub_list(t, d - 1, @limit + 1)

  defp scrub(t, d) when is_map(t),
    do: t |> Enum.take(@limit + 1) |> Map.new(fn {k, v} -> {scrub(k, d - 1), scrub(v, d - 1)} end)

  defp scrub(t, _), do: t

  defp scrub_list([], _d, _n), do: []
  defp scrub_list(_rest, _d, 0), do: []
  defp scrub_list([h | t], d, n), do: [scrub(h, d) | scrub_list(t, d, n - 1)]
  # The tail of an improper list.
  defp scrub_list(tail, d, _n), do: scrub(tail, d)

  # A child id or supervisor name can be text from the app's users. Control
  # characters (0x1F, the fingerprint's separator, which HealCore.Signal
  # refuses, among them) become U+FFFD, so such a name still makes a signal;
  # and a name is at most @max_name bytes.
  defp text(name, max \\ @max_name) do
    name
    |> Clean.text(max)
    |> String.replace(@controls, "\uFFFD")
    |> Clean.text(max)
  end

  # Only the type of a reason (`HealProbe.Clean.reason_type/1`).
  defp short(reason), do: Clean.reason_type(reason)

  defp event_time(%{meta: %{time: us}}) when is_integer(us),
    do: DateTime.from_unix!(us, :microsecond)

  defp event_time(_), do: DateTime.utc_now()
end
