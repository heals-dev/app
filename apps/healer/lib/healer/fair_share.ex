defmodule Healer.FairShare do
  @moduledoc """
  The fair-share rule for a cap that several sub-parties share (the
  patients of one principal, the senders of one patient and executor, ...).

  **Fair share past the cap.** Below `cap`, an entry is admitted. At or past
  it, an entry is still admitted for a sub-key that holds less than its fair
  share: `cap` divided by the number of sub-keys holding entries (this one
  counted, also when it holds none yet). So the largest holders are refused
  first, and one sub-party flooding the cap can't take another's room. A
  hard total of twice the cap bounds what all of them hold together.
  """

  @doc """
  Whether a new entry is admitted: `total` entries are held under the cap
  now, `mine` of them by this entry's sub-key, and `holders` sub-keys hold
  at least one (this one included if `mine > 0`).
  """
  @spec admit?(non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          boolean()
  def admit?(total, cap, mine, holders) do
    holders = if mine == 0, do: holders + 1, else: holders
    total < cap or (total < 2 * cap and mine * holders < cap)
  end

  @doc """
  `admit?/4` from the counts per sub-key (`%{sub_key => count}`) and this
  entry's sub-key.
  """
  @spec admit?(%{optional(term()) => non_neg_integer()}, non_neg_integer(), term()) :: boolean()
  def admit?(counts, cap, sub_key) when is_map(counts) do
    held = Enum.reject(counts, fn {_k, n} -> n <= 0 end)
    total = Enum.sum_by(held, &elem(&1, 1))
    admit?(total, cap, Map.get(counts, sub_key, 0), length(held))
  end
end
