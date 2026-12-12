defmodule HealCore.Signal do
  @moduledoc """
  A symptom reported by a probe: a crash, a supervisor giving up, a telemetry
  reading, a failed vital, detected drift or a security event.

  The shape follows CloudEvents loosely (`id`, `source`, `subject`, `time`,
  `data`), so signals from non-BEAM probes can share the format later.

  The `fingerprint/1` of a signal identifies *what kind of problem* it is, not
  the single occurrence: two crashes of the same worker share a fingerprint.
  Triage uses it to correlate signals into one incident.
  """

  @kinds [:crash, :supervisor_gave_up, :telemetry, :log, :vital, :drift, :security]
  @severities [:debug, :info, :warning, :error, :critical]

  @fields [:id, :patient, :kind, :source, :at, :severity, :subject, :data]

  @enforce_keys [:id, :patient, :kind, :source, :at]
  defstruct [:id, :patient, :kind, :source, :at, severity: :info, subject: nil, data: %{}]

  @type kind :: :crash | :supervisor_gave_up | :telemetry | :log | :vital | :drift | :security
  @type severity :: :debug | :info | :warning | :error | :critical

  @type t :: %__MODULE__{
          id: String.t(),
          patient: atom() | String.t(),
          kind: kind(),
          source: atom() | String.t(),
          at: DateTime.t(),
          severity: severity(),
          subject: atom() | String.t() | nil,
          data: map()
        }

  @doc "The signal kinds a probe may report."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The severities, lowest first."
  @spec severities() :: [severity()]
  def severities, do: @severities

  @doc """
  Builds a signal from a map or keyword list, filling in `id` and `at` when
  they are missing.

      iex> {:ok, s} = HealCore.Signal.new(patient: :patient_zero, kind: :crash, source: MyApp.Worker)
      iex> s.severity
      :info
  """
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {:invalid, atom(), term()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    attrs =
      attrs
      |> Map.put_new_lazy(:id, &new_id/0)
      |> Map.put_new_lazy(:at, &DateTime.utc_now/0)

    with :ok <- check(:id, attrs[:id], &(is_binary(&1) and &1 != "")),
         :ok <- check(:patient, attrs[:patient], &name?/1),
         :ok <- check(:kind, attrs[:kind], &(&1 in @kinds)),
         :ok <- check(:source, attrs[:source], &name?/1),
         :ok <- check(:at, attrs[:at], &match?(%DateTime{}, &1)),
         :ok <- check(:severity, Map.get(attrs, :severity, :info), &(&1 in @severities)),
         :ok <- check(:subject, attrs[:subject], &(is_nil(&1) or name?(&1))),
         :ok <- check(:data, Map.get(attrs, :data, %{}), &is_map/1) do
      {:ok, struct!(__MODULE__, Map.take(attrs, @fields))}
    end
  end

  @doc """
  A stable fingerprint for correlating signals: the same patient, kind,
  source and subject always give the same fingerprint, whatever the id, time,
  severity or data.

  The rule is language-neutral so every probe and SDK computes the same value
  (`docs/14-protocol.md`): the first 16 hex characters of the SHA-256 of
  `patient`, `kind`, `source` and `subject` as strings, joined by the unit
  separator `0x1F` (which `new/1` refuses in any of them, so no two problems
  join into the same input). Atoms become their string form (`PatientZero.Worker`
  becomes `"Elixir.PatientZero.Worker"`) and a missing subject is `""`.
  """
  @spec fingerprint(t()) :: String.t()
  def fingerprint(%__MODULE__{} = s), do: s |> digest() |> binary_part(0, 16)

  @doc """
  The whole SHA-256 that `fingerprint/1` is cut from, in lowercase hex (64
  characters). The fingerprint is 64 bits, so another problem's signal can
  be searched for that shares it; a healer that must tell problems apart
  for sure keys on more of this digest (`Healer.Triage`).
  """
  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{} = s) do
    [s.patient, s.kind, s.source, s.subject || ""]
    |> Enum.map_join(<<0x1F>>, &to_string/1)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp new_id, do: 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  # A name never holds the digest's separator 0x1F: with it, two different
  # problems (source "a\x1Fb" and subject "c", source "a" and subject
  # "b\x1Fc") would join into the same input, so the same digest.
  defp name?(value) when is_atom(value) and not is_nil(value),
    do: name?(Atom.to_string(value))

  defp name?(value) when is_binary(value),
    do: value != "" and not String.contains?(value, <<0x1F>>)

  defp name?(_value), do: false

  defp check(field, value, fun) do
    if fun.(value), do: :ok, else: {:error, {:invalid, field, value}}
  end
end
