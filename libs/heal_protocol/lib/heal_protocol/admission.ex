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
    * `:store_started_at` (optional): when the probe's nonce store was
      created (`DateTime`). A step issued before it is `:expired`: the store
      can't know whether that step already ran, for example before a
      restart. No skew applies here, so a restart soon after a step was
      issued can't readmit it. Every probe passes it.
    * `:session_id`: the probe's current session (`Welcome.session_id`). A
      step issued for another session, or for none, is a `:replay`: a
      restart or reconnect starts a new session, so a captured step can't
      run again, whatever its times say. Without it every step is refused.
    * `:seen_nonce?`: `(nonce -> boolean)`, true if already used
    * `:registered?`: `(remedy_name -> boolean)`
    * `:kill_switch?`: boolean
    * `:within_limits?`: `(step -> boolean)`, local rate and blast-radius limits
    * `:validate`: `(step -> :ok | {:error, term})`, the remedy's own validation

  The probe must record the nonce (until the step expires) of every step that
  gets past the session check, admitted or refused (`spends_nonce?/1`), so the
  same envelope is a replay from then on: a step refused for a passing reason
  (the kill switch, a rate limit, its params) can't be sent again and run
  later in the session. `check/2` gives the decoded step with a refusal for
  that.

  ## Freshness

  A step is `:expired` when it expired more than the skew (30 s) ago, was
  issued more than the skew in the future, is valid for longer than
  300 s (`max_lifetime_seconds/0`), or was issued before the nonce store
  started. Together these mean every step that can be
  admitted was issued while the current in-memory nonce store was running,
  so a restart can't readmit a step that already ran.
  """

  alias HealProtocol.{Convert, Envelope}
  alias Heals.V1.{SignedEnvelope, TreatmentStep}

  @skew_seconds 30
  @max_lifetime_seconds 300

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

  @doc "The longest a step may be valid, from issued_at to expires_at, in seconds."
  @spec max_lifetime_seconds() :: pos_integer()
  def max_lifetime_seconds, do: @max_lifetime_seconds

  @doc "How far clocks may disagree, in seconds."
  @spec skew_seconds() :: pos_integer()
  def skew_seconds, do: @skew_seconds

  @doc """
  Whether a refusal for `reason` uses up the step's nonce: every refusal past
  the signature, patient, expiry and session checks (and the nonce check
  itself). An admitted step always does.
  """
  @spec spends_nonce?(reason()) :: boolean()
  def spends_nonce?(reason),
    do: reason in [:unknown_remedy, :kill_switch, :rate_limited, :invalid_params]

  @doc "Admits a signed treatment step, or says why not."
  @spec admit(SignedEnvelope.t(), map()) :: {:ok, TreatmentStep.t()} | {:reject, reason()}
  def admit(%SignedEnvelope{} = envelope, ctx) do
    case check(envelope, ctx) do
      {:ok, step} -> {:ok, step}
      {:reject, reason, _step} -> {:reject, reason}
    end
  end

  @doc """
  Like `admit/2`, but a refusal carries the decoded step (nil when the
  signature didn't verify), so the probe can spend its nonce
  (`spends_nonce?/1`).
  """
  @spec check(SignedEnvelope.t(), map()) ::
          {:ok, TreatmentStep.t()} | {:reject, reason(), TreatmentStep.t() | nil}
  def check(%SignedEnvelope{} = envelope, ctx) do
    case signature(envelope, ctx) do
      {:ok, step} ->
        case checks(step, ctx) do
          {:ok, step} -> {:ok, step}
          {:reject, reason} -> {:reject, reason, step}
        end

      {:reject, reason} ->
        {:reject, reason, nil}
    end
  end

  defp checks(step, ctx) do
    with :ok <- reject_unless(step.patient == ctx.patient, :patient_mismatch),
         :ok <- reject_unless(fresh?(step, ctx), :expired),
         :ok <- reject_unless(this_session?(step, ctx), :replay),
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

  defp fresh?(%TreatmentStep{issued_at: issued_at, expires_at: expires_at}, ctx) do
    with {:ok, issued} <- Convert.from_timestamp(issued_at),
         {:ok, expires} <- Convert.from_timestamp(expires_at) do
      not after?(ctx.now, DateTime.add(expires, @skew_seconds)) and
        not after?(issued, DateTime.add(ctx.now, @skew_seconds)) and
        DateTime.diff(expires, issued, :millisecond) <= @max_lifetime_seconds * 1000 and
        not before_store?(issued, Map.get(ctx, :store_started_at))
    else
      _ -> false
    end
  end

  defp this_session?(%TreatmentStep{session_id: id}, ctx) do
    current = Map.get(ctx, :session_id)
    is_binary(current) and current != "" and id == current
  end

  defp before_store?(_issued, nil), do: false

  defp before_store?(issued, %DateTime{} = started), do: after?(started, issued)

  defp after?(a, b), do: DateTime.compare(a, b) == :gt

  defp reject_unless(true, _reason), do: :ok
  defp reject_unless(false, reason), do: {:reject, reason}
end
