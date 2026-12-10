defmodule HealCore.Remedy do
  @moduledoc """
  The behaviour every remedy implements. A remedy is one typed, validated
  action that the executor may apply to a patient: restart a child, quarantine
  a message, toggle a flag.

  Remedies are a closed catalogue: a patient registers the modules it allows
  in its probe, and nothing else can run there. Agents never call remedies;
  they propose treatments that name them (see `docs/05-safety-and-guardrails.md`).

  ## Contract

    * `describe/0` returns static metadata. The policy gate trusts this
      metadata, never an agent's claim about risk.
    * `validate/1` checks and normalises params. It must not change anything.
    * `apply/1` performs the action and returns an undo token.
    * `rollback/1` takes that token and undoes the action. A `:forward_only`
      remedy returns `{:error, :forward_only}`.
  """

  @reversibilities [:reversible, :compensatable, :forward_only]
  @blast_radii [:process, :subtree, :application, :node, :external]

  @typedoc """
    * `:reversible`: `rollback/1` restores the previous state.
    * `:compensatable`: a different action restores the effect.
    * `:forward_only`: cannot be undone (for example revoking a credential,
      or a restart that loses process state).
  """
  @type reversibility :: :reversible | :compensatable | :forward_only
  @type blast_radius :: :process | :subtree | :application | :node | :external

  @type descriptor :: %{
          required(:name) => atom(),
          required(:level) => 0..4,
          required(:reversibility) => reversibility(),
          required(:blast_radius) => blast_radius(),
          required(:description) => String.t()
        }

  @callback describe() :: descriptor()
  @callback validate(params :: map()) :: {:ok, map()} | {:error, term()}
  @callback apply(params :: map()) :: {:ok, undo :: term()} | {:error, term()}
  @callback rollback(undo :: term()) :: :ok | {:error, term()}

  @doc """
  Loads `module`, checks that it implements this behaviour and that its
  `describe/0` is well formed, and returns the descriptor.
  """
  @spec descriptor(module()) :: {:ok, descriptor()} | {:error, term()}
  def descriptor(module) when is_atom(module) do
    with {:module, ^module} <- Code.ensure_loaded(module),
         :ok <- check_callbacks(module) do
      module.describe() |> check_descriptor(module)
    else
      {:error, :nofile} -> {:error, {:not_loaded, module}}
      {:error, _} = error -> error
    end
  end

  defp check_callbacks(module) do
    missing =
      for {fun, arity} <- [describe: 0, validate: 1, apply: 1, rollback: 1],
          not function_exported?(module, fun, arity),
          do: {fun, arity}

    if missing == [], do: :ok, else: {:error, {:missing_callbacks, module, missing}}
  end

  defp check_descriptor(%{} = d, module) do
    cond do
      not (is_atom(d[:name]) and not is_nil(d[:name])) ->
        bad(module, :name, d[:name])

      d[:level] not in 0..4 ->
        bad(module, :level, d[:level])

      d[:reversibility] not in @reversibilities ->
        bad(module, :reversibility, d[:reversibility])

      d[:blast_radius] not in @blast_radii ->
        bad(module, :blast_radius, d[:blast_radius])

      not (is_binary(d[:description]) and d[:description] != "") ->
        bad(module, :description, d[:description])

      true ->
        {:ok, Map.take(d, [:name, :level, :reversibility, :blast_radius, :description])}
    end
  end

  defp check_descriptor(other, module), do: bad(module, :descriptor, other)

  defp bad(module, field, value), do: {:error, {:invalid_descriptor, module, field, value}}
end
