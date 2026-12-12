defmodule Healer.Healing.Contract.Rule do
  @moduledoc """
  One validated contract rule (`Healer.Healing.Contracts`). `type` is
  `:count`, `:vital`, `:error_rate`, `:absent` or `:adapter`; the other
  fields are what that type reads.
  """

  @enforce_keys [:name, :type]
  defstruct [
    :name,
    :type,
    :kinds,
    :source,
    :subject,
    :min_severity,
    :vital,
    :agg,
    :op,
    :threshold,
    :window_ms,
    :adapter,
    :senders,
    args: %{},
    missing: :healthy,
    severity: :error,
    builtin: false
  ]

  @type op :: :> | :>= | :< | :<=
  @type t :: %__MODULE__{
          name: String.t(),
          type: :count | :vital | :error_rate | :absent | :adapter,
          kinds: [String.t()] | nil,
          source: String.t() | nil,
          subject: String.t() | nil,
          min_severity: atom() | nil,
          vital: String.t() | {String.t(), String.t()} | nil,
          agg: atom() | nil,
          op: op() | nil,
          threshold: number() | nil,
          window_ms: pos_integer() | nil,
          adapter: module() | nil,
          senders: [:patient | :probe | :ingest | String.t()] | nil,
          args: map(),
          missing: :healthy | :unknown | :degraded,
          severity: :warning | :error | :critical,
          builtin: boolean()
        }

  @doc "How a rule reads, for logs and evidence: `p95(checkout.charge) > 800`."
  @spec describe(t()) :: String.t()
  def describe(%__MODULE__{type: :count} = r),
    do: "count(#{Enum.join(r.kinds, "|")}#{filters(r)}) #{r.op} #{r.threshold}"

  def describe(%__MODULE__{type: :vital} = r), do: "#{r.agg}(#{r.vital}) #{r.op} #{r.threshold}"

  def describe(%__MODULE__{type: :error_rate, vital: {e, t}} = r),
    do: "error_rate(#{e}/#{t}) #{r.op} #{r.threshold}"

  def describe(%__MODULE__{type: :error_rate} = r),
    do: "error_rate(#{r.vital}) #{r.op} #{r.threshold}"

  def describe(%__MODULE__{type: :absent} = r), do: "absent(#{r.vital})"
  def describe(%__MODULE__{type: :adapter} = r), do: "adapter(#{inspect(r.adapter)})"

  defp filters(r) do
    [source: r.source, subject: r.subject, min_severity: r.min_severity]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Enum.map_join(fn {k, v} -> ", #{k}: #{v}" end)
  end
end
