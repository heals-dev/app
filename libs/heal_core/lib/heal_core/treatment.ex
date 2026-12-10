defmodule HealCore.Treatment do
  @moduledoc """
  A plan to heal one incident: ordered remedy steps, at one ladder level.

  A treatment is data. Runbooks and agents produce it, the policy gate checks
  it, and only the executor applies it, step by step, recording each undo
  token so the treatment can be compensated in reverse order
  (see `docs/11-rollback.md`).
  """

  @enforce_keys [:id, :patient, :level, :steps]
  defstruct [:id, :patient, :incident_id, :level, steps: [], reason: nil]

  @type step :: %{remedy: atom(), params: map()}

  @type t :: %__MODULE__{
          id: String.t(),
          patient: atom() | String.t(),
          incident_id: String.t() | nil,
          level: 0..4,
          steps: [step(), ...],
          reason: String.t() | nil
        }

  @doc "Builds a treatment, checking its shape (not whether the remedies exist)."
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {:invalid, atom(), term()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    attrs =
      Map.put_new_lazy(attrs, :id, fn ->
        16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
      end)

    cond do
      not (is_atom(attrs[:patient]) or is_binary(attrs[:patient])) or attrs[:patient] in [nil, ""] ->
        {:error, {:invalid, :patient, attrs[:patient]}}

      attrs[:level] not in 0..4 ->
        {:error, {:invalid, :level, attrs[:level]}}

      not valid_steps?(attrs[:steps]) ->
        {:error, {:invalid, :steps, attrs[:steps]}}

      true ->
        {:ok,
         struct!(
           __MODULE__,
           Map.take(attrs, [:id, :patient, :incident_id, :level, :steps, :reason])
         )}
    end
  end

  defp valid_steps?([_ | _] = steps), do: Enum.all?(steps, &valid_step?/1)
  defp valid_steps?(_), do: false

  defp valid_step?(%{remedy: remedy, params: params}) when is_atom(remedy) and is_map(params),
    do: not is_nil(remedy)

  defp valid_step?(_), do: false
end
