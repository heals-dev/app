defmodule HealProtocol.AdmissionTest do
  @moduledoc "Freshness edges the shared vectors don't reach."
  use ExUnit.Case, async: true

  alias HealProtocol.{Admission, Convert, Envelope, JSON}
  alias Heals.V1.TreatmentStep

  setup do
    pair = Envelope.generate_keypair(:ecdsa_p384_sha384)
    %{pair: pair, keys: %{"k" => %{algorithm: :ecdsa_p384_sha384, public: pair.public}}}
  end

  defp ctx(keys, extra) do
    Map.merge(
      %{
        keys: keys,
        patient: "p",
        now: DateTime.utc_now(),
        session_id: "s",
        seen_nonce?: fn _ -> false end,
        registered?: fn _ -> true end,
        kill_switch?: false,
        within_limits?: fn _ -> true end,
        validate: fn _ -> :ok end
      },
      extra
    )
  end

  defp step(issued, expires) do
    %TreatmentStep{
      treatment_id: "t",
      patient: "p",
      action: :ACTION_APPLY,
      remedy: "r",
      params: JSON.to_struct(%{}),
      issued_at: issued && Convert.timestamp(issued),
      expires_at: expires && Convert.timestamp(expires),
      nonce: :crypto.strong_rand_bytes(16),
      session_id: "s"
    }
  end

  test "without store_started_at there is no bound on how old the issue time is", %{
    pair: pair,
    keys: keys
  } do
    now = DateTime.utc_now()
    env = Envelope.sign(step(DateTime.add(now, -200), DateTime.add(now, 60)), "k", pair)
    assert {:ok, _} = Admission.admit(env, ctx(keys, %{}))

    assert {:reject, :expired} =
             Admission.admit(env, ctx(keys, %{store_started_at: DateTime.add(now, -10)}))
  end

  test "a step without an expiry is expired", %{pair: pair, keys: keys} do
    env = Envelope.sign(step(DateTime.utc_now(), nil), "k", pair)
    assert {:reject, :expired} = Admission.admit(env, ctx(keys, %{}))
  end

  test "the limits are 30 s skew and 300 s lifetime" do
    assert Admission.skew_seconds() == 30
    assert Admission.max_lifetime_seconds() == 300
  end

  describe "an envelope's payload is wire-checked before it is decoded" do
    import Bitwise

    defp ld(num, bin), do: <<num <<< 3 ||| 2>> <> varint(byte_size(bin)) <> bin
    defp varint(n) when n < 128, do: <<n>>
    defp varint(n), do: <<(n &&& 127) ||| 128>> <> varint(n >>> 7)

    # A step whose params repeat a singular field: the decoder would merge
    # thousands of one-element lists with `++`.
    defp quadratic do
      one = ld(6, ld(1, <<0x1A, 0>>))
      params = ld(1, ld(1, "k") <> ld(2, :binary.copy(one, 20_000)))
      TreatmentStep.encode(%TreatmentStep{treatment_id: "t-x", step_index: 3}) <> ld(6, params)
    end

    test "decode_step refuses it, and a well-formed step decodes" do
      assert :error = Envelope.decode_step(quadratic())
      assert :error = Envelope.decode_step(<<255, 255>>)

      assert {:ok, %TreatmentStep{treatment_id: "t"}} =
               Envelope.decode_step(TreatmentStep.encode(%TreatmentStep{treatment_id: "t"}))
    end

    test "verify refuses it even with a good signature", %{pair: pair, keys: keys} do
      payload = quadratic()
      sig = :crypto.sign(:ecdsa, :sha384, payload, [pair.private, :secp384r1])

      envelope = %Heals.V1.SignedEnvelope{
        payload: payload,
        key_id: "k",
        signature: sig,
        algorithm: "ecdsa-p384-sha384"
      }

      assert {:error, :bad_signature} = Envelope.verify(envelope, keys)
    end
  end
end
