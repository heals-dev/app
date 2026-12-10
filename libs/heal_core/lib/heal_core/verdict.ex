defmodule HealCore.Verdict do
  @moduledoc """
  The result of evaluating a patient's Health Contract
  (see `docs/10-known-good-and-policies.md`).

    * `:healthy`: the contract holds; a Known-Good Snapshot may be recorded.
    * `:degraded`: vitals are off, invariants hold.
    * `:drifted`: observed state differs from declared state.
    * `:violated`: a security or compliance invariant is broken.
    * `:unknown`: not enough data. The healer never acts on `:unknown`.
  """

  @verdicts [:healthy, :degraded, :drifted, :violated, :unknown]

  @type t :: :healthy | :degraded | :drifted | :violated | :unknown

  @doc "All verdicts."
  @spec all() :: [t()]
  def all, do: @verdicts

  @doc "Whether the healer may plan a treatment for this verdict."
  @spec actionable?(t()) :: boolean()
  def actionable?(verdict) when verdict in [:degraded, :drifted, :violated], do: true
  def actionable?(verdict) when verdict in [:healthy, :unknown], do: false

  @doc """
  Whether evidence must be captured before any remedy that destroys state
  (containment first).
  """
  @spec forensics_first?(t()) :: boolean()
  def forensics_first?(:violated), do: true
  def forensics_first?(verdict) when verdict in @verdicts, do: false
end
