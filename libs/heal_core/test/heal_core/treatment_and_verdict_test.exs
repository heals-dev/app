defmodule HealCore.TreatmentAndVerdictTest do
  use ExUnit.Case, async: true

  alias HealCore.{Treatment, Verdict}

  @step %{remedy: :quarantine_message, params: %{}}

  test "a treatment needs a patient, a level and at least one well-formed step" do
    assert {:ok, %Treatment{level: 2, steps: [@step]}} =
             Treatment.new(patient: :patient_zero, level: 2, steps: [@step])

    assert {:error, {:invalid, :steps, []}} =
             Treatment.new(patient: :patient_zero, level: 2, steps: [])

    assert {:error, {:invalid, :steps, _}} =
             Treatment.new(patient: :p, level: 2, steps: [%{remedy: "x", params: %{}}])

    assert {:error, {:invalid, :level, 5}} = Treatment.new(patient: :p, level: 5, steps: [@step])
    assert {:error, {:invalid, :patient, nil}} = Treatment.new(level: 1, steps: [@step])
  end

  test "the healer never acts on healthy or unknown" do
    refute Verdict.actionable?(:healthy)
    refute Verdict.actionable?(:unknown)
    assert Enum.all?([:degraded, :drifted, :violated], &Verdict.actionable?/1)
  end

  test "only a violated verdict requires forensics first" do
    assert Verdict.forensics_first?(:violated)
    refute Enum.any?(Verdict.all() -- [:violated], &Verdict.forensics_first?/1)
  end
end
