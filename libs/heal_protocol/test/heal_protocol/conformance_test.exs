defmodule HealProtocol.ConformanceTest do
  @moduledoc "Runs the shared protocol vectors that every language must pass."
  use ExUnit.Case, async: true

  alias HealProtocol.Admission
  alias Heals.V1.{SignedEnvelope, TreatmentStep}

  @vectors "../../protocol/conformance/vectors.json" |> File.read!() |> Jason.decode!()

  test "fingerprints match the language-neutral rule" do
    for v <- @vectors["fingerprints"] do
      {:ok, s} =
        HealCore.Signal.new(%{
          patient: v["patient"],
          kind: String.to_existing_atom(v["kind"]),
          source: v["source"],
          subject: if(v["subject"] == "", do: nil, else: v["subject"])
        })

      assert HealCore.Signal.fingerprint(s) == v["fingerprint"],
             v["patient"] <> "/" <> v["source"]
    end
  end

  test "the admission order is the documented one" do
    assert Enum.map(Admission.order(), &Atom.to_string/1) == @vectors["admission_order"]
  end

  for v <- @vectors["admission"] do
    @v v
    test "admission: #{v["name"]}" do
      envelope = @v["envelope_b64"] |> Base.decode64!() |> SignedEnvelope.decode()
      result = Admission.admit(envelope, context(@v["context"]))

      case @v["expect"] do
        "ok" -> assert {:ok, %TreatmentStep{}} = result
        reason -> assert result == {:reject, String.to_existing_atom(reason)}
      end
    end
  end

  defp context(c) do
    seen = MapSet.new(c["seen_nonces_hex"], &Base.decode16!(&1, case: :lower))
    {:ok, now, 0} = DateTime.from_iso8601(c["now"])

    %{
      keys: %{@vectors["key_id"] => Base.decode16!(@vectors["public_key_hex"], case: :lower)},
      patient: c["patient"],
      now: now,
      seen_nonce?: &MapSet.member?(seen, &1),
      registered?: &(&1 in c["registered"]),
      kill_switch?: c["kill_switch"],
      within_limits?: fn _ -> c["within_limits"] end,
      validate: fn _ -> if c["valid_params"], do: :ok, else: {:error, :bad} end
    }
  end
end
