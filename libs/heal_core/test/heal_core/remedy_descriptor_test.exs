defmodule HealCore.RemedyDescriptorTest do
  use ExUnit.Case, async: true

  alias HealCore.Remedy

  @good %{
    name: :noop,
    domain: :app,
    level: 1,
    reversibility: :reversible,
    blast_radius: :process,
    description: "Does nothing."
  }

  # Builds a throwaway remedy module whose describe/0 returns `descriptor`.
  defp remedy_with(descriptor) do
    name = Module.concat(__MODULE__, "R#{System.unique_integer([:positive])}")

    Module.create(
      name,
      quote do
        @behaviour HealCore.Remedy
        def describe, do: unquote(Macro.escape(descriptor))
        def validate(p), do: {:ok, p}
        def apply(_), do: {:ok, nil}
        def rollback(_), do: :ok
      end,
      Macro.Env.location(__ENV__)
    )

    name
  end

  test "accepts every level, reversibility and blast radius in the documented ranges" do
    for level <- 0..4,
        rev <- [:reversible, :compensatable, :forward_only],
        blast <- [:process, :subtree, :application, :node, :external] do
      mod = remedy_with(%{@good | level: level, reversibility: rev, blast_radius: blast})

      assert {:ok, %{level: ^level, reversibility: ^rev, blast_radius: ^blast}} =
               Remedy.descriptor(mod)
    end
  end

  test "accepts each domain, and the set is app, infra and ops" do
    assert Remedy.domains() == [:app, :infra, :ops]

    for domain <- Remedy.domains() do
      mod = remedy_with(%{@good | domain: domain})
      assert {:ok, %{domain: ^domain}} = Remedy.descriptor(mod)
    end
  end

  test "names the field that is wrong" do
    cases = [
      {:name, nil},
      {:name, "noop"},
      {:domain, nil},
      {:domain, :security},
      {:level, -1},
      {:level, 5},
      {:level, 1.0},
      {:reversibility, :maybe},
      {:blast_radius, :galaxy},
      {:description, ""},
      {:description, nil}
    ]

    for {field, value} <- cases do
      mod = remedy_with(Map.put(@good, field, value))
      assert {:error, {:invalid_descriptor, ^mod, ^field, ^value}} = Remedy.descriptor(mod)
    end
  end

  test "rejects a describe/0 that doesn't return a map" do
    mod = remedy_with(name: :noop)

    assert {:error, {:invalid_descriptor, ^mod, :descriptor, [name: :noop]}} =
             Remedy.descriptor(mod)
  end

  test "drops keys outside the contract, so the gate only sees declared metadata" do
    mod = remedy_with(Map.put(@good, :trust_me, true))
    assert {:ok, descriptor} = Remedy.descriptor(mod)
    refute Map.has_key?(descriptor, :trust_me)
    assert Map.keys(descriptor) |> Enum.sort() == Enum.sort(Map.keys(@good))
  end
end
