defmodule HealCore.SignalTest do
  use ExUnit.Case, async: true

  alias HealCore.Signal

  doctest Signal

  @valid [patient: :patient_zero, kind: :crash, source: PatientZero.Orders.Worker]

  test "new/1 fills in id, time and defaults" do
    assert {:ok, %Signal{} = s} = Signal.new(@valid)
    assert byte_size(s.id) == 32
    assert %DateTime{} = s.at
    assert s.severity == :info
    assert s.data == %{}
  end

  test "new/1 accepts a map with string names" do
    assert {:ok, s} =
             Signal.new(%{
               patient: "billing",
               kind: :vital,
               source: "http_probe",
               subject: "checkout"
             })

    assert s.subject == "checkout"
  end

  test "new/1 rejects bad fields and names the field" do
    assert {:error, {:invalid, :kind, :explosion}} =
             Signal.new(Keyword.put(@valid, :kind, :explosion))

    assert {:error, {:invalid, :patient, nil}} = Signal.new(Keyword.delete(@valid, :patient))
    assert {:error, {:invalid, :patient, ""}} = Signal.new(Keyword.put(@valid, :patient, ""))

    assert {:error, {:invalid, :severity, :meh}} =
             Signal.new(Keyword.put(@valid, :severity, :meh))

    assert {:error, {:invalid, :data, "x"}} = Signal.new(Keyword.put(@valid, :data, "x"))
    assert {:error, {:invalid, :at, "now"}} = Signal.new(Keyword.put(@valid, :at, "now"))
  end

  test "new/1 ignores unknown keys" do
    assert {:ok, s} = Signal.new(Keyword.put(@valid, :colour, :red))
    refute Map.has_key?(s, :colour)
  end

  test "the digest's separator is refused in names, so two problems can't share a digest" do
    for field <- [:patient, :source, :subject] do
      bad = "a" <> <<0x1F>> <> "b"
      assert {:error, {:invalid, ^field, ^bad}} = Signal.new(Keyword.put(@valid, field, bad))
    end

    # The pair that would collide: neither half is a signal.
    assert {:error, _} = Signal.new(Keyword.merge(@valid, source: "a\x1Fb", subject: "c"))
    assert {:error, _} = Signal.new(Keyword.merge(@valid, source: "a", subject: "b\x1Fc"))
    assert {:error, _} = Signal.new(Keyword.put(@valid, :source, :"a\x1Fb"))
  end

  test "fingerprint/1 identifies the problem, not the occurrence" do
    {:ok, a} = Signal.new(@valid ++ [severity: :error, data: %{reason: "boom"}])
    {:ok, b} = Signal.new(@valid ++ [severity: :critical, data: %{reason: "bang"}])
    {:ok, other} = Signal.new(Keyword.put(@valid, :source, PatientZero.EventSink))

    assert Signal.fingerprint(a) == Signal.fingerprint(b)
    assert Signal.fingerprint(a) != Signal.fingerprint(other)
    assert Signal.fingerprint(a) =~ ~r/\A[0-9a-f]{16}\z/
  end
end
