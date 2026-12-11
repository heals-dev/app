defmodule Healer.Triage do
  @moduledoc """
  Routes each signal to the open incident with the same patient and
  fingerprint, starting one if needed. The fingerprint is always recomputed
  here; a probe's own fingerprint is never trusted.

  Every signal, from a probe or from HTTP ingest, comes through here, so this
  is where it is made safe to store (`normalize/1`): an id or patient that
  doesn't fit its column or holds a NUL byte is rejected; source and subject
  are cut to #{255} bytes; NUL bytes and invalid UTF-8 in any string become
  U+FFFD; data strings are capped.

  A patient has at most `max_open_per_patient` incidents open at a time from
  each principal (config `:triage`, default 100; principals below). Past that,
  that principal's new fingerprints for the patient go to one overflow
  incident of its own for the patient (source `heals.overflow`, which no
  runbook matches), so a flood of distinct signals can't start unbounded
  processes. The signals keep their own kind, so health still sees them. The
  cap is per principal so that one sender (say, an ingest token allowed to
  report for the patient) can't use up the patient's room and push the
  patient's own probe signals into an overflow that no runbook treats.

  All patients together have at most `max_open_total` incidents open (default
  5000), so made-up patient names can't start unbounded processes either. Past
  that, signals go to one global overflow incident (patient `heals.overflow`);
  each signal is still stored under its own patient. Opening an incident is
  serialised (count, decide, start under one lock), so concurrent senders
  can't overrun either cap.

  Each incident also counts against the principal whose signal opened it: an
  HTTP ingest token (`ingest:token-N`), tokenless loopback ingest
  (`ingest:loopback`), a multi-patient probe's certificate (`probe:<id>`),
  a single-patient probe's certificate (`patient:<name>`), or a plaintext
  loopback probe (`loopback:<name>`). A principal has at most `max_open_per_principal`
  incidents open (default 500); past that its new fingerprints go to an
  overflow incident of its own (patient `heals.overflow`). So one sender that
  may report for many patients can't fill the global cap and stop new
  incidents, and treatments, for everyone else: it takes ten principals at
  their cap to reach the global one, which stays as the last resort.
  """

  require Logger

  alias HealCore.Signal
  alias Healer.Incident.Case
  alias Healer.LogText

  @attempts 3

  @doc """
  Records a signal against its incident. Returns the incident id.

  If the incident's process is gone when the signal arrives (it crashed and
  is restarting, or it just closed), the registry can still point at it for
  a moment. Triage then looks again and retries, up to #{@attempts} times.
  """
  @spec ingest(Signal.t(), String.t() | nil) :: {:ok, Ecto.UUID.t()} | {:error, term()}
  def ingest(%Signal{} = signal, principal \\ nil) do
    with {:ok, signal} <- normalize(signal) do
      key = {to_string(signal.patient), Signal.fingerprint(signal)}
      ingest(key, signal, principal || "patient:" <> to_string(signal.patient), @attempts)
    end
  end

  @overflow "heals-overflow"
  @global_overflow_patient "heals.overflow"
  @default_max_open 100
  @default_max_total 5_000
  @default_max_principal 500

  # The incident a new fingerprint opens: its own, the patient's overflow, or
  # the global overflow. Called with the open lock held.
  defp route({patient, _fp} = key, signal, principal) do
    cfg = Application.fetch_env!(:healer, :triage)
    max = cfg[:max_open_per_patient] || @default_max_open
    total = cfg[:max_open_total] || @default_max_total
    per_principal = cfg[:max_open_per_principal] || @default_max_principal
    open_total = Registry.count(Healer.IncidentRegistry)
    overflowed = %{signal | source: "heals.overflow", subject: nil}

    cond do
      principal_count(principal) >= per_principal ->
        Logger.warning(
          "triage: #{LogText.quoted(principal)} has #{per_principal} open incidents; signal goes to its overflow"
        )

        {{@global_overflow_patient, principal_overflow(principal)}, overflowed}

      open_total >= total ->
        Logger.warning("triage: #{total} incidents open; signal goes to the global overflow")
        {{@global_overflow_patient, @overflow}, overflowed}

      open_count(patient, principal) < max ->
        {key, signal}

      true ->
        Logger.warning(
          "triage: #{LogText.quoted(patient)} has #{max} open incidents from #{LogText.quoted(principal)}; signal goes to its overflow"
        )

        {{patient, principal_overflow(principal)}, overflowed}
    end
  end

  defp principal_count(principal) do
    Registry.count_select(Healer.IncidentRegistry, [
      {{:_, :_, :"$1"}, [{:==, :"$1", principal}], [true]}
    ])
  end

  # One overflow incident per principal (globally, and per patient); the fingerprint names it by hash, so
  # it fits its column whatever the principal.
  defp principal_overflow(principal),
    do: @overflow <> "-" <> Base.encode16(:crypto.hash(:sha256, principal), case: :lower)

  # The patient's incidents opened by this principal; the registry value is
  # the principal that opened each one.
  defp open_count(patient, principal) do
    Registry.count_select(Healer.IncidentRegistry, [
      {{{:"$1", :_}, :_, :"$2"}, [{:andalso, {:==, :"$1", patient}, {:==, :"$2", principal}}],
       [true]}
    ])
  end

  @column 255
  @data_string 4_096
  @data_depth 8

  @doc "The signal made safe to store, or why it can't be."
  @spec normalize(Signal.t()) :: {:ok, Signal.t()} | {:error, {:invalid_signal, atom()}}
  def normalize(%Signal{} = s) do
    cond do
      not key?(s.id) ->
        {:error, {:invalid_signal, :id}}

      not key?(to_string(s.patient)) ->
        {:error, {:invalid_signal, :patient}}

      true ->
        {:ok,
         %{
           s
           | source: field(s.source),
             subject: s.subject && field(s.subject),
             data: data(s.data, 0)
         }}
    end
  end

  # Ids and patients are keys: changing them would merge or misroute, so a bad
  # one is refused, not repaired.
  defp key?(v),
    do:
      is_binary(v) and v != "" and byte_size(v) <= @column and String.valid?(v) and
        not String.contains?(v, <<0>>)

  @doc """
  A free-text column (source, subject) made safe to store: invalid UTF-8 and
  NUL replaced, cut to #{@column} bytes without splitting a character.

  The work is bounded by the column, not the input: only a prefix is looked
  at, since nothing past it can reach the result (cleaning only grows a
  string, and a character that crosses the prefix end crosses the column).
  """
  @spec field(term()) :: String.t()
  def field(v), do: v |> to_string() |> prefix(@column * 4) |> clean() |> cut(@column)

  defp prefix(v, n) when byte_size(v) <= n, do: v
  defp prefix(v, n), do: binary_part(v, 0, n)

  defp clean(v), do: v |> String.replace_invalid("\uFFFD") |> String.replace(<<0>>, "\uFFFD")

  # At most n bytes, never splitting a character.
  defp cut(v, n) when byte_size(v) <= n, do: v

  defp cut(v, n) do
    v
    |> String.graphemes()
    |> Enum.reduce_while({"", 0}, fn g, {acc, size} ->
      if size + byte_size(g) > n,
        do: {:halt, {acc, size}},
        else: {:cont, {acc <> g, size + byte_size(g)}}
    end)
    |> elem(0)
  end

  defp data(_v, depth) when depth > @data_depth, do: nil
  defp data(v, _depth) when is_binary(v), do: v |> clean() |> cut(@data_string)
  defp data(v, depth) when is_list(v), do: Enum.map(v, &data(&1, depth + 1))

  defp data(%{} = v, depth) when not is_struct(v),
    do: Map.new(v, fn {k, val} -> {data_key(k), data(val, depth + 1)} end)

  defp data(v, _depth), do: v

  defp data_key(k) when is_binary(k), do: k |> clean() |> cut(@column)
  defp data_key(k), do: k

  defp ingest(_key, _signal, _principal, 0), do: {:error, :incident_unavailable}

  defp ingest(key, signal, principal, attempts) do
    with {:ok, pid} <- incident_for(key, signal, principal) do
      try do
        Case.record(pid, signal, principal)
      catch
        :exit, {reason, _} = exit ->
          if gone?(reason) do
            Process.sleep(5)
            ingest(key, signal, principal, attempts - 1)
          else
            exit(exit)
          end
      end
    end
  end

  # The process ended between the registry lookup and the call.
  defp gone?(reason) when reason in [:noproc, :normal, :shutdown], do: true
  defp gone?({:shutdown, _}), do: true
  defp gone?(_), do: false

  defp incident_for(key, signal, principal) do
    case Registry.lookup(Healer.IncidentRegistry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        # Count, decide and start under one lock, so concurrent senders can't
        # each see room under a cap and all start an incident.
        :global.trans(
          {{__MODULE__, :open}, self()},
          fn -> open(route(key, signal, principal), principal) end,
          [node()]
        )
    end
  end

  defp open({key, opener}, principal) do
    case Registry.lookup(Healer.IncidentRegistry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(
               Healer.IncidentSupervisor,
               {Case, {key, opener, principal}}
             ) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end
    end
  end
end
