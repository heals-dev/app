defmodule HealCore.SignalEdgeTest do
  use ExUnit.Case, async: true

  alias HealCore.Signal

  @valid %{patient: :patient_zero, kind: :crash, source: PatientZero.Orders.Worker}

  test "kinds and severities are the documented sets, severities lowest first" do
    assert Signal.kinds() ==
             [:crash, :supervisor_gave_up, :telemetry, :log, :vital, :drift, :security]

    assert Signal.severities() == [:debug, :info, :warning, :error, :critical]
  end

  test "every documented kind and severity is accepted" do
    for kind <- Signal.kinds(), severity <- Signal.severities() do
      assert {:ok, %Signal{kind: ^kind, severity: ^severity}} =
               Signal.new(Map.merge(@valid, %{kind: kind, severity: severity}))
    end
  end

  test "an explicit id and time are kept, not regenerated" do
    at = ~U[2026-12-10 12:00:00Z]

    assert {:ok, %Signal{id: "sig-1", at: ^at}} =
             Signal.new(Map.merge(@valid, %{id: "sig-1", at: at}))
  end

  test "generated ids are unique" do
    ids = for _ <- 1..100, do: elem(Signal.new(@valid), 1).id
    assert length(Enum.uniq(ids)) == 100
  end

  test "rejects an empty id, a bad source and a bad subject" do
    assert {:error, {:invalid, :id, ""}} = Signal.new(Map.put(@valid, :id, ""))
    assert {:error, {:invalid, :source, nil}} = Signal.new(Map.delete(@valid, :source))
    assert {:error, {:invalid, :source, 42}} = Signal.new(Map.put(@valid, :source, 42))
    assert {:error, {:invalid, :subject, ""}} = Signal.new(Map.put(@valid, :subject, ""))
    assert {:error, {:invalid, :subject, %{}}} = Signal.new(Map.put(@valid, :subject, %{}))
  end

  test "rejects nil as a name even though nil is an atom" do
    assert {:error, {:invalid, :patient, nil}} = Signal.new(Map.put(@valid, :patient, nil))
  end

  test "the subject is part of the fingerprint" do
    {:ok, a} = Signal.new(Map.put(@valid, :subject, "order-1"))
    {:ok, b} = Signal.new(Map.put(@valid, :subject, "order-2"))
    {:ok, none} = Signal.new(@valid)

    assert length(Enum.uniq(Enum.map([a, b, none], &Signal.fingerprint/1))) == 3
  end

  test "the fingerprint is the first 16 hex characters of the whole digest" do
    {:ok, s} = Signal.new(@valid)
    digest = Signal.digest(s)
    assert byte_size(digest) == 64
    assert String.starts_with?(digest, Signal.fingerprint(s))
  end

  test "the patient and kind are part of the fingerprint" do
    {:ok, base} = Signal.new(@valid)
    {:ok, other_patient} = Signal.new(Map.put(@valid, :patient, :billing))
    {:ok, other_kind} = Signal.new(Map.put(@valid, :kind, :supervisor_gave_up))

    refute Signal.fingerprint(base) == Signal.fingerprint(other_patient)
    refute Signal.fingerprint(base) == Signal.fingerprint(other_kind)
  end

  test "an atom and its string form give the same fingerprint, so every language agrees" do
    {:ok, atom} = Signal.new(@valid)
    {:ok, string} = Signal.new(Map.put(@valid, :patient, "patient_zero"))
    assert Signal.fingerprint(atom) == Signal.fingerprint(string)
  end

  test "the fingerprint follows the documented, language-neutral rule" do
    {:ok, s} =
      Signal.new(%{
        patient: "checkout",
        kind: :crash,
        source: "pod/checkout-7f9",
        subject: "order-1"
      })

    expected =
      :crypto.hash(:sha256, "checkout\x1Fcrash\x1Fpod/checkout-7f9\x1Forder-1")
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    assert Signal.fingerprint(s) == expected
  end
end
