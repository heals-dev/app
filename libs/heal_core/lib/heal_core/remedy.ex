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
      Params from the healer arrive as JSON: string keys, strings, booleans,
      and numbers as floats (`2` arrives as `2.0`). Turn names into atoms only
      with `String.to_existing_atom/1`.
    * `apply/1` performs the action and returns an undo token. One that
      fails after it changed something returns `{:error, {:partial,
      reason}}`: the probe then doesn't report a plain failure (which says
      nothing changed), and the healer ends the treatment interrupted.
    * `rollback/1` takes that token and undoes the action. A `:forward_only`
      remedy returns `{:error, :forward_only}`.
  """

  @domains [:app, :infra, :ops]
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

  @typedoc """
  Which part of the estate the remedy acts on (ADR-0007). A tag for policy
  scoping, reports and the console, not a package boundary.

    * `:app`: inside an application (processes, queues, flags, code).
    * `:infra`: hosts, clusters, networks, IaC-managed resources.
    * `:ops`: operational controls such as secrets, credentials, access and pipelines.
  """
  @type domain :: :app | :infra | :ops

  @type descriptor :: %{
          required(:name) => atom(),
          required(:domain) => domain(),
          required(:level) => 0..4,
          required(:reversibility) => reversibility(),
          required(:blast_radius) => blast_radius(),
          required(:description) => String.t()
        }

  @callback describe() :: descriptor()
  @callback validate(params :: map()) :: {:ok, map()} | {:error, term()}
  @callback apply(params :: map()) :: {:ok, undo :: term()} | {:error, term()}
  @callback rollback(undo :: term()) :: :ok | {:error, term()}

  @doc "The domains a remedy can belong to."
  @spec domains() :: [domain()]
  def domains, do: @domains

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

  @descriptor_fields [:name, :domain, :level, :reversibility, :blast_radius, :description]

  defp check_descriptor(%{} = d, module) do
    case Enum.find(@descriptor_fields, &(not valid?(&1, d[&1]))) do
      nil -> {:ok, Map.take(d, @descriptor_fields)}
      field -> bad(module, field, d[field])
    end
  end

  defp check_descriptor(other, module), do: bad(module, :descriptor, other)

  defp valid?(:name, v), do: is_atom(v) and not is_nil(v)
  defp valid?(:domain, v), do: v in @domains
  defp valid?(:level, v), do: v in 0..4
  defp valid?(:reversibility, v), do: v in @reversibilities
  defp valid?(:blast_radius, v), do: v in @blast_radii
  defp valid?(:description, v), do: is_binary(v) and v != ""

  defp bad(module, field, value), do: {:error, {:invalid_descriptor, module, field, value}}
end
