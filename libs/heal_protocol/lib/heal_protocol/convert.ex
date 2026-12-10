defmodule HealProtocol.Convert do
  @moduledoc """
  Converts between `HealCore` types and `Afaik.V1` wire messages.

  Signals become CloudEvents-shaped `Afaik.V1.Signal`s with
  `type: "afaik.signal.<kind>"`. Coming back, the patient, source and subject
  are strings, and the fingerprint is recomputed rather than trusted.
  """

  alias Afaik.V1
  alias HealCore.Signal
  alias HealProtocol.JSON

  @severities %{
    debug: :SEVERITY_DEBUG,
    info: :SEVERITY_INFO,
    warning: :SEVERITY_WARNING,
    error: :SEVERITY_ERROR,
    critical: :SEVERITY_CRITICAL
  }
  @severities_back Map.new(@severities, fn {k, v} -> {v, k} end)

  @domains %{app: :DOMAIN_APP, infra: :DOMAIN_INFRA, ops: :DOMAIN_OPS}
  @domains_back Map.new(@domains, fn {k, v} -> {v, k} end)

  @reversibilities %{
    reversible: :REVERSIBILITY_REVERSIBLE,
    compensatable: :REVERSIBILITY_COMPENSATABLE,
    forward_only: :REVERSIBILITY_FORWARD_ONLY
  }
  @reversibilities_back Map.new(@reversibilities, fn {k, v} -> {v, k} end)

  @blast_radii %{
    process: :BLAST_RADIUS_PROCESS,
    subtree: :BLAST_RADIUS_SUBTREE,
    application: :BLAST_RADIUS_APPLICATION,
    node: :BLAST_RADIUS_NODE,
    external: :BLAST_RADIUS_EXTERNAL
  }
  @blast_radii_back Map.new(@blast_radii, fn {k, v} -> {v, k} end)

  @kinds_back Map.new(Signal.kinds(), fn k -> {"afaik.signal." <> Atom.to_string(k), k} end)

  # ---- Signals --------------------------------------------------------------

  @doc "A `HealCore.Signal` as a wire `Afaik.V1.Signal`, with its fingerprint."
  @spec signal_to_wire(Signal.t()) :: V1.Signal.t()
  def signal_to_wire(%Signal{} = s) do
    %V1.Signal{
      id: s.id,
      source: to_string(s.source),
      type: "afaik.signal." <> Atom.to_string(s.kind),
      subject: if(s.subject, do: to_string(s.subject), else: ""),
      time: timestamp(s.at),
      data: JSON.to_struct(s.data),
      patient: to_string(s.patient),
      severity: Map.fetch!(@severities, s.severity),
      fingerprint: Signal.fingerprint(s)
    }
  end

  @doc """
  A wire signal as a `HealCore.Signal`. Unknown types or severities are
  refused, never guessed.
  """
  @spec signal_from_wire(V1.Signal.t()) :: {:ok, Signal.t()} | {:error, term()}
  def signal_from_wire(%V1.Signal{} = w) do
    with {:ok, kind} <- fetch(@kinds_back, w.type, :type),
         {:ok, severity} <- fetch(@severities_back, w.severity, :severity),
         {:ok, at} <- from_timestamp(w.time) do
      Signal.new(%{
        id: w.id,
        patient: w.patient,
        kind: kind,
        source: w.source,
        subject: blank_to_nil(w.subject),
        at: at,
        severity: severity,
        data: JSON.from_struct(w.data)
      })
    end
  end

  # ---- Remedy descriptors ---------------------------------------------------

  @doc "A checked remedy descriptor (`HealCore.Remedy.descriptor/1`) as a wire message."
  @spec descriptor_to_wire(HealCore.Remedy.descriptor(), String.t()) :: V1.RemedyDescriptor.t()
  def descriptor_to_wire(d, params_schema \\ "") do
    %V1.RemedyDescriptor{
      name: Atom.to_string(d.name),
      domain: Map.fetch!(@domains, d.domain),
      level: d.level,
      reversibility: Map.fetch!(@reversibilities, d.reversibility),
      blast_radius: Map.fetch!(@blast_radii, d.blast_radius),
      description: d.description,
      params_schema: params_schema
    }
  end

  @doc """
  A wire descriptor as a map in `HealCore.Remedy` shape, with the name as a
  string: a remote name must never become a new atom.
  """
  @spec descriptor_from_wire(V1.RemedyDescriptor.t()) :: {:ok, map()} | {:error, term()}
  def descriptor_from_wire(%V1.RemedyDescriptor{} = w) do
    with {:ok, domain} <- fetch(@domains_back, w.domain, :domain),
         {:ok, rev} <- fetch(@reversibilities_back, w.reversibility, :reversibility),
         {:ok, blast} <- fetch(@blast_radii_back, w.blast_radius, :blast_radius),
         :ok <- check(w.name != "", :name, w.name),
         :ok <- check(w.level in 0..4, :level, w.level),
         :ok <- check(w.description != "", :description, w.description) do
      {:ok,
       %{
         name: w.name,
         domain: domain,
         level: w.level,
         reversibility: rev,
         blast_radius: blast,
         description: w.description,
         params_schema: w.params_schema
       }}
    end
  end

  # ---- Time -----------------------------------------------------------------

  @doc false
  def timestamp(%DateTime{} = dt) do
    us = DateTime.to_unix(dt, :microsecond)
    %Google.Protobuf.Timestamp{seconds: div(us, 1_000_000), nanos: rem(us, 1_000_000) * 1000}
  end

  @doc false
  def from_timestamp(nil), do: {:error, {:invalid, :time, nil}}

  def from_timestamp(%Google.Protobuf.Timestamp{seconds: s, nanos: n}) do
    case DateTime.from_unix(s * 1_000_000 + div(n, 1000), :microsecond) do
      {:ok, dt} -> {:ok, dt}
      {:error, _} -> {:error, {:invalid, :time, {s, n}}}
    end
  end

  defp fetch(map, key, field) do
    case Map.fetch(map, key) do
      {:ok, v} -> {:ok, v}
      :error -> {:error, {:invalid, field, key}}
    end
  end

  defp check(true, _field, _value), do: :ok
  defp check(false, field, value), do: {:error, {:invalid, field, value}}

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(s), do: s
end
