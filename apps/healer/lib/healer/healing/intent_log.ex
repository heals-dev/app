defmodule Healer.Healing.IntentLog do
  @moduledoc """
  The write-ahead intent log: what the healer is about to do, written
  *before* it does it, and what happened, written after (`docs/11-rollback.md`).

  Append-only and hash-chained: each entry's hash is SHA-384 over the previous
  hash and the entry's canonical JSON (seq, treatment, event, data, time), so
  editing, removing or reordering any entry breaks `verify/0`.

  One process appends, so the chain has a single writer.
  """
  use GenServer

  import Ecto.Query

  alias Healer.Healing.IntentEntry
  alias Healer.Repo

  @genesis :binary.copy(<<0>>, 48)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Appends an entry; returns it once it is stored."
  @spec append(Ecto.UUID.t() | nil, String.t(), map()) ::
          {:ok, IntentEntry.t()} | {:error, term()}
  def append(treatment_id, event, data \\ %{}) when is_binary(event) and is_map(data),
    do: GenServer.call(__MODULE__, {:append, treatment_id, event, data})

  @doc "The entries of one treatment, in order."
  @spec for_treatment(Ecto.UUID.t()) :: [IntentEntry.t()]
  def for_treatment(id),
    do: Repo.all(from e in IntentEntry, where: e.treatment_id == ^id, order_by: e.seq)

  @doc "Checks the whole chain. `{:error, seq}` names the first entry that doesn't hold."
  @spec verify() :: :ok | {:error, {:broken_at, integer()}}
  def verify do
    IntentEntry
    |> order_by(:seq)
    |> Repo.all()
    |> Enum.reduce_while({@genesis, 0}, fn e, {prev, last_seq} ->
      ok? = e.seq == last_seq + 1 and e.prev_hash == prev and e.hash == hash(prev, e)
      if ok?, do: {:cont, {e.hash, e.seq}}, else: {:halt, {:broken, e.seq}}
    end)
    |> case do
      {:broken, seq} -> {:error, {:broken_at, seq}}
      _ -> :ok
    end
  end

  @impl true
  def init(:ok), do: {:ok, nil}

  @impl true
  def handle_call({:append, treatment_id, event, data}, _from, state) do
    {prev, seq} = head()

    entry = %IntentEntry{
      seq: seq + 1,
      treatment_id: treatment_id,
      event: event,
      data: stringify(data),
      at: DateTime.utc_now(),
      prev_hash: prev
    }

    {:reply, Repo.insert(%{entry | hash: hash(prev, entry)}), state}
  end

  # Read from the database each time: the log may have been appended to by a
  # previous run of the healer.
  defp head do
    case Repo.one(
           from e in IntentEntry, order_by: [desc: e.seq], limit: 1, select: {e.hash, e.seq}
         ) do
      nil -> {@genesis, 0}
      head -> head
    end
  end

  defp hash(prev, e) do
    canonical =
      Jason.encode!([e.seq, e.treatment_id, e.event, sorted(e.data), DateTime.to_iso8601(e.at)])

    :crypto.hash(:sha384, prev <> canonical)
  end

  # JSON maps have no order; sort keys so the hash is stable after a round
  # trip through the database.
  defp sorted(%{} = map), do: map |> Enum.sort() |> Enum.map(fn {k, v} -> [k, sorted(v)] end)
  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(other), do: other

  defp stringify(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)

  defp stringify(atom) when is_atom(atom) and atom not in [nil, true, false],
    do: Atom.to_string(atom)

  defp stringify(other), do: other
end
