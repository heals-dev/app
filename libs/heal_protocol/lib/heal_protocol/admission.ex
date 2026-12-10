defmodule HealProtocol.Admission do
  @moduledoc """
  The checks a probe runs on a `TreatmentRequest` before running anything, in
  the order `docs/14-protocol.md` fixes. The first failure wins and nothing runs.

  This module is pure: the probe passes in its own state as a context, so
  the same logic is easy to test and to mirror in every SDK. The shared test
  vectors in `protocol/conformance/` pin the behaviour across languages.

  ## Context

    * `:keys`: pinned healer keys, `%{key_id => %{algorithm: alg, public: key}}`
    * `:allowed_algorithms` (optional): defaults to ML-DSA-87 and ECDSA P-384
      (`HealProtocol.Envelope.default_allowed/0`); Ed25519 only if listed
    * `:patient`: this probe's patient name (string)
    * `:now`: the current time (`DateTime`)
    * `:seen_nonce?`: `(nonce -> boolean)`, true if already used
    * `:registered?`: `(remedy_name -> boolean)`
    * `:kill_switch?`: boolean
    * `:within_limits?`: `(step -> boolean)`, local rate and blast-radius limits
    * `:validate`: `(step -> :ok | {:error, term})`, the remedy's own validation

  The probe must record the nonce of an admitted step (until it expires) so it
  can't be replayed.
  """

  alias HealProtocol.{Convert, Envelope}
  alias Heals.V1.{SignedEnvelope, TreatmentStep}

  @skew_seconds 30

  @type reason ::
          :bad_signature
          | :patient_mismatch
          | :expired
          | :replay
          | :unknown_remedy
          | :kill_switch
          | :rate_limited
          | :invalid_params

  @doc "The order in which checks run."
  @spec order() :: [reason()]
  def order,
    do: [
      :bad_signature,
      :patient_mismatch,
      :expired,
      :replay,
      :unknown_remedy,
      :kill_switch,
      :rate_limited,
      :invalid_params
    ]

  @doc "Admits a signed treatment step, or says why not."
  @spec admit(SignedEnvelope.t(), map()) :: {:ok, TreatmentStep.t()} | {:reject, reason()}
  def admit(%SignedEnvelope{} = envelope, ctx) do
    with {:ok, step} <- signature(envelope, ctx),
         :ok <- reject_unless(step.patient == ctx.patient, :patient_mismatch),
         :ok <- reject_unless(fresh?(step, ctx.now), :expired),
         :ok <- reject_unless(not ctx.seen_nonce?.(step.nonce), :replay),
         :ok <- reject_unless(ctx.registered?.(step.remedy), :unknown_remedy),
         :ok <- reject_unless(not ctx.kill_switch?, :kill_switch),
         :ok <- reject_unless(ctx.within_limits?.(step), :rate_limited),
         :ok <- reject_unless(ctx.validate.(step) == :ok, :invalid_params) do
      {:ok, step}
    end
  end

  @doc "The wire enum value for a rejection reason."
  @spec to_wire(reason()) :: atom()
  def to_wire(reason), do: :"REJECT_REASON_#{reason |> Atom.to_string() |> String.upcase()}"

  defp signature(envelope, ctx) do
    case Envelope.verify(
           envelope,
           ctx.keys,
           Map.get(ctx, :allowed_algorithms, Envelope.default_allowed())
         ) do
      {:ok, step} -> {:ok, step}
      {:error, :bad_signature} -> {:reject, :bad_signature}
    end
  end

  defp fresh?(%TreatmentStep{expires_at: expires_at}, now) do
    case Convert.from_timestamp(expires_at) do
      {:ok, expires} -> DateTime.compare(now, DateTime.add(expires, @skew_seconds)) != :gt
      {:error, _} -> false
    end
  end

  defp reject_unless(true, _reason), do: :ok
  defp reject_unless(false, reason), do: {:reject, reason}
end
