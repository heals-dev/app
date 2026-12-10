defmodule HealCore.TreatmentEdgeTest do
  use ExUnit.Case, async: true

  alias HealCore.{Treatment, Verdict}

  @step %{remedy: :restart_child, params: %{supervisor: Sup, child: :worker}}

  test "keeps the incident, reason and step order; generates an id" do
    steps = [%{remedy: :quarantine_message, params: %{}}, @step]

    assert {:ok, t} =
             Treatment.new(%{
               patient: "billing",
               incident_id: "inc-1",
               level: 2,
               steps: steps,
               reason: "poison order at head of queue"
             })

    assert t.incident_id == "inc-1"
    assert t.reason == "poison order at head of queue"
    assert t.steps == steps
    assert t.id =~ ~r/\A[0-9a-f]{32}\z/
  end

  test "keeps an explicit id and ignores unknown keys" do
    assert {:ok, %Treatment{id: "tr-1"} = t} =
             Treatment.new(id: "tr-1", patient: :p, level: 0, steps: [@step], approved: true)

    refute Map.has_key?(t, :approved)
  end

  test "every level from 0 to 4 is valid" do
    for level <- 0..4 do
      assert {:ok, %Treatment{level: ^level}} =
               Treatment.new(patient: :p, level: level, steps: [@step])
    end
  end

  test "rejects malformed steps" do
    bad = [
      nil,
      @step,
      [%{remedy: nil, params: %{}}],
      [%{remedy: :x}],
      [%{params: %{}}],
      [%{remedy: :x, params: [a: 1]}],
      [@step, :not_a_step]
    ]

    for steps <- bad do
      assert {:error, {:invalid, :steps, ^steps}} =
               Treatment.new(patient: :p, level: 1, steps: steps)
    end
  end

  test "rejects an empty patient and a non-integer level" do
    assert {:error, {:invalid, :patient, ""}} =
             Treatment.new(patient: "", level: 1, steps: [@step])

    assert {:error, {:invalid, :patient, 7}} = Treatment.new(patient: 7, level: 1, steps: [@step])

    assert {:error, {:invalid, :level, "2"}} =
             Treatment.new(patient: :p, level: "2", steps: [@step])
  end

  test "verdicts: the full set, and unknown verdicts raise" do
    assert Verdict.all() == [:healthy, :degraded, :drifted, :violated, :unknown]
    # Built at runtime: the compiler's type checker rightly rejects a literal.
    not_a_verdict = String.to_atom("fine")
    assert_raise FunctionClauseError, fn -> Verdict.actionable?(not_a_verdict) end
    assert_raise FunctionClauseError, fn -> Verdict.forensics_first?(not_a_verdict) end
  end
end
