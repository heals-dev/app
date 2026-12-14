defmodule Healer.Incident.Case do
  @moduledoc """
  One process per open incident. It is the only writer for its incident, so
  updates to one incident never race.

  On start it resumes the open incident from the database, so a crash or a
  healer restart loses nothing. With none open, it creates the incident only
  with the first signal it admits, in one transaction: a signal that is a
  duplicate (an alert sent again after its incident closed) opens nothing,
  and its answer is the incident that holds it already. So no incident is
  ever opened with no signal. It closes itself after `quiet_after_ms`
  without new signals: the timer is armed when the process starts, whether
  it resumed an incident or has none yet, so one whose first signal could
  not be stored still ends. A close the database refuses is
  tried again after another quiet period, three attempts in all; then the
  process ends and leaves the incident open in the database, for the next
  signal (or the startup sweep) to resume or close.

  The process is `:temporary`: one that crashes is not restarted, so a
  database outage can't turn into a restart loop that ends the shared
  `Healer.IncidentSupervisor` (and every other incident with it). Its
  incident stays open in the database and the next signal for it resumes it.

  Emits telemetry: `[:healer, :incident, :opened | :updated | :closed]`
  with `%{signal_count: n}` and `%{incident: incident}`.

  Phase 1 only sees; diagnosis and treatment arrive in Phase 2.
  """
  use GenServer, restart: :temporary

  import Ecto.Query

  alias HealCore.Signal
  alias Healer.Incidents.{Incident, SignalEvent}
  alias Healer.Repo

  require Logger

  @doc false
  # Registered under its key, with the principal that opened it as the value
  # (Healer.Triage counts a principal's open incidents by it); an incident it
  # opens keeps that principal as its opener (Healer.Retention).
  def start_link({key, signal, principal}) do
    GenServer.start_link(__MODULE__, {key, signal, principal},
      name: {:via, Registry, {Healer.IncidentRegistry, key, principal}}
    )
  end

  def start_link({key, signal}), do: start_link({key, signal, nil})

  @doc """
  Records a signal from `sender` (the principal that sent it). Duplicates
  (same patient, sender and signal id) are ignored; the same id from another
  sender is another signal.
  """
  @spec record(pid(), Signal.t(), String.t()) :: {:ok, Ecto.UUID.t()} | {:error, term()}
  def record(pid, %Signal{} = signal, sender \\ "") do
    timeout = Application.fetch_env!(:healer, :triage)[:record_timeout_ms]
    GenServer.call(pid, {:record, signal, sender}, timeout)
  end

  @impl true
  def init({{patient, fingerprint}, first_signal, principal}) do
    quiet = Application.fetch_env!(:healer, :triage)[:quiet_after_ms]

    case safe_resume(patient, fingerprint) do
      {:ok, incident} ->
        state = %{
          incident: incident,
          opening: %{
            patient: patient,
            fingerprint: fingerprint,
            signal: first_signal,
            principal: principal
          },
          quiet_after: quiet,
          timer: nil,
          close_failures: 0
        }

        {:ok, rearm(state)}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  # A database error while starting is a failed start (Healer.Triage gets
  # the error), not a crash.
  defp safe_resume(patient, fingerprint) do
    {:ok, resume(patient, fingerprint)}
  rescue
    e -> {:error, {:store_failed, e.__struct__}}
  end

  @impl true
  def handle_call({:record, signal, sender}, _from, state) do
    if collides?(state, signal),
      do: {:reply, {:error, :fingerprint_collision}, state},
      else: record_new(signal, sender, state)
  end

  # No incident yet: the first signal admitted opens it.
  defp record_new(signal, sender, %{incident: nil} = state) do
    case safe_open(state.opening, signal, sender) do
      {:ok, incident} ->
        emit(:opened, incident)
        {:reply, {:ok, incident.id}, rearm(%{state | incident: incident})}

      # Already stored, in an incident that closed: nothing to open, and
      # nothing for this process to hold a place in the caps for.
      {:duplicate, nil} ->
        {:stop, :normal, {:error, :duplicate}, state}

      {:duplicate, held_by} ->
        {:stop, :normal, {:ok, held_by}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp record_new(signal, sender, state) do
    case safe_store(state.incident, signal, sender) do
      {:ok, :new, incident} ->
        emit(:updated, incident)
        {:reply, {:ok, incident.id}, rearm(%{state | incident: incident})}

      {:ok, :duplicate, incident} ->
        {:reply, {:ok, incident.id}, rearm(state)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # A signal of another problem (kind, source, subject) whose 64-bit
  # fingerprint is the same: it never joins this incident (Healer.Triage).
  # An overflow incident takes signals of any problem.
  # Before the incident exists, its problem is the signal that opens it.
  defp collides?(%{opening: %{fingerprint: "heals-overflow" <> _}}, _signal), do: false

  defp collides?(%{incident: %Incident{} = incident}, signal) do
    incident.kind != Atom.to_string(signal.kind) or incident.source != to_string(signal.source) or
      incident.subject != (signal.subject && to_string(signal.subject))
  end

  defp collides?(%{opening: %{signal: %Signal{} = opener}}, signal) do
    opener.kind != signal.kind or to_string(opener.source) != to_string(signal.source) or
      (opener.subject && to_string(opener.subject)) !=
        (signal.subject && to_string(signal.subject))
  end

  defp collides?(_state, _signal), do: false

  @close_attempts 3

  @impl true
  # Nothing was opened: nothing to close.
  def handle_info({:quiet, ref}, %{timer: ref, incident: nil} = state),
    do: {:stop, :normal, state}

  def handle_info({:quiet, ref}, %{timer: ref} = state) do
    case close(state.incident) do
      {:ok, closed} ->
        emit(:closed, closed)
        {:stop, :normal, %{state | incident: closed}}

      {:error, reason} ->
        failures = state.close_failures + 1

        if failures >= @close_attempts do
          Logger.warning(
            "triage: incident #{state.incident.id} could not be closed (#{inspect(reason)}); " <>
              "it stays open until its next signal or the startup sweep"
          )

          {:stop, {:shutdown, :close_failed}, state}
        else
          {:noreply, rearm(%{state | close_failures: failures}, false)}
        end
    end
  end

  # A timer that was replaced by a newer one.
  def handle_info({:quiet, _stale}, state), do: {:noreply, state}

  defp close(incident) do
    incident
    |> Ecto.Changeset.change(status: "closed", closed_at: DateTime.utc_now())
    |> Repo.update()
    |> case do
      {:ok, closed} -> {:ok, closed}
      {:error, _changeset} -> {:error, :rejected}
    end
  rescue
    e -> {:error, e.__struct__}
  end

  # A new quiet period; a new signal (reset?) also starts the close
  # attempts again.
  defp rearm(state, reset? \\ true) do
    if state.timer, do: Process.cancel_timer(state.timer)
    ref = make_ref()
    Process.send_after(self(), {:quiet, ref}, state.quiet_after)
    %{state | timer: ref, close_failures: if(reset?, do: 0, else: state.close_failures)}
  end

  defp resume(patient, fingerprint) do
    Repo.one(
      from(i in Incident,
        where: i.patient == ^patient and i.fingerprint == ^fingerprint and i.status == "open"
      )
    )
  end

  # The incident and its first signal, together or not at all. The incident
  # takes its problem from the signal triage routed here (`opening.signal`:
  # an overflow's, when it overflowed), or else from the signal itself.
  defp safe_open(opening, signal, sender) do
    Repo.transaction(fn ->
      s = opening.signal || signal
      seen = occurred_at(s.at, DateTime.utc_now())

      incident =
        Repo.insert!(%Incident{
          patient: opening.patient,
          fingerprint: opening.fingerprint,
          kind: Atom.to_string(s.kind),
          source: to_string(s.source),
          subject: s.subject && to_string(s.subject),
          severity: Atom.to_string(s.severity),
          status: "open",
          signal_count: 0,
          first_seen_at: seen,
          last_seen_at: seen,
          opener: opening.principal
        })

      case store(incident, signal, sender) do
        {:ok, :new, incident} -> incident
        {:ok, :duplicate, _incident} -> Repo.rollback(:duplicate)
        {:error, reason} -> Repo.rollback({:error, reason})
      end
    end)
    |> case do
      {:ok, incident} -> {:ok, incident}
      {:error, :duplicate} -> {:duplicate, held_by(signal, sender)}
      {:error, {:error, reason}} -> {:error, reason}
    end
  rescue
    e -> {:error, {:store_failed, e.__struct__}}
  end

  # The incident a duplicate signal was stored in.
  defp held_by(s, sender) do
    Repo.one(
      from e in SignalEvent,
        where:
          e.patient == ^to_string(s.patient) and e.sender == ^sender and e.signal_id == ^s.id,
        select: e.incident_id
    )
  end

  # One signal the database refuses is that signal's error, never the end of
  # the incident (or, repeated, of the healer).
  defp safe_store(incident, signal, sender) do
    store(incident, signal, sender)
  rescue
    e -> {:error, {:store_failed, e.__struct__}}
  end

  # A sender's clock may be ahead, by mistake or on purpose: a failure is never
  # later than its arrival plus this skew, so a future-dated crash can't keep a
  # patient degraded, or an incident open and first in the list (its first and
  # last seen times are clamped the same way).
  @max_skew_ms 30_000

  @doc false
  @spec occurred_at(DateTime.t(), DateTime.t()) :: DateTime.t()
  def occurred_at(at, received_at) do
    latest = DateTime.add(received_at, @max_skew_ms, :millisecond)
    at |> usec() |> then(&if(DateTime.compare(&1, latest) == :gt, do: usec(latest), else: &1))
  end

  defp store(incident, s, sender) do
    now = DateTime.utc_now()

    row = %{
      id: Ecto.UUID.generate(),
      incident_id: incident.id,
      signal_id: s.id,
      sender: sender,
      patient: to_string(s.patient),
      kind: Atom.to_string(s.kind),
      source: to_string(s.source),
      subject: s.subject && to_string(s.subject),
      severity: Atom.to_string(s.severity),
      data: s.data,
      occurred_at: occurred_at(s.at, now),
      received_at: now
    }

    seen = row.occurred_at

    # insert_all reports how many rows went in: 0 means this signal was a redelivery.
    case Repo.insert_all(SignalEvent, [row],
           on_conflict: :nothing,
           conflict_target: [:patient, :sender, :signal_id]
         ) do
      {0, _} ->
        {:ok, :duplicate, incident}

      {1, _} ->
        incident
        |> Ecto.Changeset.change(
          signal_count: incident.signal_count + 1,
          last_seen_at: later(incident.last_seen_at, seen),
          severity: higher(incident.severity, Atom.to_string(s.severity))
        )
        |> Repo.update()
        |> case do
          {:ok, updated} -> {:ok, :new, updated}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # Sources send times at any precision (Alertmanager: whole seconds); the
  # database stores microseconds.
  defp usec(%DateTime{microsecond: {us, _}} = dt), do: %{dt | microsecond: {us, 6}}

  defp later(a, b), do: if(DateTime.compare(b, a) == :gt, do: b, else: a)

  @ranks Signal.severities() |> Enum.map(&Atom.to_string/1) |> Enum.with_index() |> Map.new()
  defp higher(a, b), do: if(@ranks[b] > @ranks[a], do: b, else: a)

  defp emit(event, incident) do
    :telemetry.execute([:healer, :incident, event], %{signal_count: incident.signal_count}, %{
      incident: incident
    })
  end
end
