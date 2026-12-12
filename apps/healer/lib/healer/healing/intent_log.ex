defmodule Healer.Healing.IntentLog do
  @moduledoc """
  The write-ahead intent log: what the healer is about to do, written
  *before* it does it, and what happened, written after (`docs/11-rollback.md`).

  Append-only and chained: each entry's hash is HMAC-SHA-384, keyed with
  `HEALS_INTENT_LOG_KEY` (config `:intent_log, key:`, at least 32 bytes), over
  the previous hash and the entry's canonical JSON (seq, treatment, event,
  data, time). Editing, removing or reordering any entry breaks `verify/0`,
  and without the key, which the database doesn't hold, nobody can write a
  chain that verifies. The healer refuses to start without a key, and with
  the tests' fixed one outside the tests (`Healer.RuntimeConfig`); dev reads
  the dev scripts' random one (`tools/dev/keys/intent_log.key`).

  The database enforces append-only too: UPDATE, DELETE and TRUNCATE on
  `intent_log` raise (migration `20261211000003`).

  Cutting entries off the end leaves a shorter chain that still verifies, so
  anchor the head outside Postgres: every append logs it
  (`intent log head seq=... hash=...`), and `head/0` returns it. Keep those
  somewhere else (log shipping, a ticket, a signed note) and check with
  `verify(anchor: %{seq: seq, hash: hash})`. A head set as `:intent_log,
  anchor:` (`HEALS_INTENT_LOG_ANCHOR`, `<seq>:<hex hash>`) is checked at
  boot (`last/1`): the chain must still reach it.

  Entries written before the key existed carry `alg: "sha384"` (unkeyed) and
  verify with the old rule, but only as a prefix, and only up to the seq set
  in `:intent_log, legacy_unkeyed_until:` (default 0: none). Without it a
  chain rewritten with unkeyed entries, or any other algorithm, never
  verifies.

  One process appends, so the chain has a single writer in a healer. Each
  append also holds a Postgres advisory lock while it reads the head and
  writes the next entry, so another OS process writing to the same database
  (`mix healer.learning promote`) waits its turn instead of failing on the
  same seq.
  """
  use GenServer

  import Ecto.Query

  require Logger

  alias Healer.Healing.IntentEntry
  alias Healer.LogText
  alias Healer.Repo

  @genesis :binary.copy(<<0>>, 48)
  @keyed "hmac-sha384"
  @min_key 32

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

  @doc """
  Checks the whole chain. `{:error, {:broken_at, seq}}` names the first entry
  that doesn't hold. With `anchor: %{seq: s, hash: h}` (a head kept outside the
  database) the chain must also reach that entry with that hash, so cutting
  entries off the end shows (`{:error, {:anchor, s}}`).
  """
  @spec verify(keyword()) :: :ok | {:error, {:broken_at, integer()} | {:anchor, integer()}}
  def verify(opts \\ []), do: chain({@genesis, 0, false}, opts[:anchor])

  # The chain from `{prev_hash, seq}` (the entry at seq holds over prev_hash)
  # to the head.
  defp chain({prev, seq, keyed?}, anchor) do
    key = key!()
    legacy = legacy_unkeyed_until()

    # Read in pages by seq, so a long chain is never loaded at once.
    Stream.unfold(seq, fn after_seq ->
      case page(after_seq) do
        [] -> nil
        entries -> {entries, List.last(entries).seq}
      end
    end)
    |> Stream.flat_map(& &1)
    |> Enum.reduce_while({prev, seq, keyed?, anchor == nil}, &step(&1, &2, key, legacy, anchor))
    |> case do
      {:broken, seq} -> {:error, {:broken_at, seq}}
      {_hash, _seq, _keyed?, true} -> :ok
      _ -> {:error, {:anchor, anchor.seq}}
    end
  end

  defp step(e, {prev, last_seq, keyed?, anchored?}, key, legacy, anchor) do
    ok? =
      e.seq == last_seq + 1 and e.prev_hash == prev and allowed_alg?(e, keyed?, legacy) and
        hash_ok?(key, prev, e)

    if ok?,
      do: {:cont, {e.hash, e.seq, keyed? or e.alg == @keyed, anchored? or at?(e, anchor)}},
      else: {:halt, {:broken, e.seq}}
  end

  defp at?(e, %{seq: seq, hash: hash}), do: e.seq == seq and e.hash == hash
  defp at?(_e, _anchor), do: false

  defp page(after_seq) do
    size = Application.get_env(:healer, :intent_log, [])[:verify_page] || 1_000
    Repo.all(from e in IntentEntry, where: e.seq > ^after_seq, order_by: e.seq, limit: ^size)
  end

  # The entry's hash over its data as stored, or, for an entry written
  # before numbers were made canonical (canonical/1), over the data as it
  # was hashed then: jsonb returns -0.0 as 0.0 and a whole float written
  # with an exponent (1.0e20) as an integer, so each such number may have
  # been either. At most #{10} of them are tried both ways.
  defp hash_ok?(key, prev, e) do
    e.hash == hash(key, prev, e) or
      Enum.any?(tl(variants(e.data)), &(e.hash == hash(key, prev, %{e | data: &1})))
  end

  @max_ambiguous 10

  defp variants(data) do
    if ambiguous(data) in 1..@max_ambiguous, do: alternatives(data), else: [data]
  end

  defp ambiguous(%{} = map), do: map |> Map.values() |> ambiguous()
  defp ambiguous(list) when is_list(list), do: Enum.reduce(list, 0, &(ambiguous(&1) + &2))
  defp ambiguous(v), do: if(length(number_forms(v)) > 1, do: 1, else: 0)

  # Every combination, the data as stored first.
  defp alternatives(%{} = map) do
    map
    |> Enum.reduce([[]], fn {k, v}, acc ->
      for kvs <- acc, alt <- alternatives(v), do: [{k, alt} | kvs]
    end)
    |> Enum.map(&Map.new/1)
  end

  defp alternatives(list) when is_list(list) do
    list
    |> Enum.reverse()
    |> Enum.reduce([[]], fn v, acc ->
      for rest <- acc, alt <- alternatives(v), do: [alt | rest]
    end)
  end

  defp alternatives(v), do: number_forms(v)

  # What a stored number may have been when it was hashed.
  defp number_forms(f) when is_float(f) and f == 0, do: [f, -0.0]

  defp number_forms(n) when is_integer(n) do
    f = n * 1.0
    if f == n and Jason.encode!(f) =~ "e", do: [n, f], else: [n]
  rescue
    ArithmeticError -> [n]
  end

  defp number_forms(v), do: [v]

  # A keyed entry is always allowed. An unkeyed (legacy) entry only before
  # any keyed one and only up to `legacy_unkeyed_until`, so a chain rewritten
  # without the key never verifies. Any other algorithm is invalid.
  defp allowed_alg?(%{alg: @keyed}, _keyed?, _legacy), do: true

  defp allowed_alg?(%{alg: "sha384", seq: seq}, keyed?, legacy),
    do: not keyed? and seq <= legacy

  defp allowed_alg?(_entry, _keyed?, _legacy), do: false

  defp legacy_unkeyed_until do
    case Application.get_env(:healer, :intent_log, [])[:legacy_unkeyed_until] do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  @doc """
  The newest entry of `event` that belongs to no treatment (the healer's
  own records, such as the kill switch), if it can be trusted to be the
  newest: `{:ok, entry | nil}`, or `{:error, why}` when it can't be read or
  doesn't hold.

  The entry's hash must hold, and so must the chain from it to the head:
  every later entry there, none missing, none changed, so a newer entry of
  `event` can't have been removed or renamed. With no entry of `event`, the
  whole chain must hold. With an anchor configured (`:intent_log, anchor:`)
  the whole chain is checked and must reach it, so entries cut off the end
  show too. The cost is one pass over the entries checked; the healer runs
  it once, at boot.
  """
  @spec last(String.t()) :: {:ok, IntentEntry.t() | nil} | {:error, term()}
  def last(event) do
    entry =
      Repo.one(
        from e in IntentEntry,
          where: e.event == ^event and is_nil(e.treatment_id),
          order_by: [desc: e.seq],
          limit: 1
      )

    anchor = configured_anchor()

    cond do
      entry == nil -> with :ok <- verify(anchor: anchor), do: {:ok, nil}
      entry.alg != @keyed -> {:error, {:broken_at, entry.seq}}
      anchor != nil -> with :ok <- verify(anchor: anchor), do: {:ok, entry}
      true -> with :ok <- chain({entry.prev_hash, entry.seq - 1, true}, nil), do: {:ok, entry}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  # The head an operator keeps outside the database, if one is configured.
  defp configured_anchor do
    case Application.get_env(:healer, :intent_log, [])[:anchor] do
      %{seq: seq, hash: hash} = anchor when is_integer(seq) and is_binary(hash) -> anchor
      nil -> nil
      _ -> raise ArgumentError, "the intent log anchor must be %{seq: integer, hash: binary}"
    end
  end

  @doc false
  # Whether the log's first keyed entry was chained with `key`: `:empty`
  # without one. The dev scripts ask it of the tests' published key, to find
  # a dev database written with it (tools/dev/intent_log_key.exs).
  @spec first_keyed_with?(binary()) :: boolean() | :empty
  def first_keyed_with?(key) when is_binary(key) do
    case Repo.one(from e in IntentEntry, where: e.alg == @keyed, order_by: e.seq, limit: 1) do
      nil -> :empty
      e -> hash_ok?(key, e.prev_hash, e)
    end
  end

  @doc "The head of the chain, to keep outside the database: `%{seq: n, hash: bytes}`."
  @spec head() :: %{seq: non_neg_integer(), hash: binary()}
  def head do
    {hash, seq} = last()
    %{seq: seq, hash: hash}
  end

  @impl true
  def init(:ok) do
    key!()
    {:ok, nil}
  end

  # The chain key. The healer doesn't start without one.
  defp key! do
    case Application.get_env(:healer, :intent_log, [])[:key] do
      key when is_binary(key) and byte_size(key) >= @min_key ->
        key

      _ ->
        raise ArgumentError,
              "the intent log needs a key of at least #{@min_key} bytes: set HEALS_INTENT_LOG_KEY " <>
                "(in dev, any tools/dev script that starts a healer makes tools/dev/keys/intent_log.key)"
    end
  end

  @impl true
  def handle_call({:append, treatment_id, event, data}, _from, state) do
    {:reply, insert(treatment_id, event, data), state}
  end

  # One process writes the log for every treatment, so an entry that can't be
  # written is an error for its caller, never a crash of the log.
  defp insert(treatment_id, event, data) do
    case Repo.transaction(fn -> locked_insert(treatment_id, event, data) end) do
      {:ok, reply} -> reply
      {:error, reply} -> reply
    end
  rescue
    e ->
      Logger.error("intent log: entry not written: #{LogText.quoted(Exception.message(e))}")

      {:error, :not_written}
  end

  # "heals" as a number: the lock every intent log writer takes.
  @lock 0x6865616C73

  defp locked_insert(treatment_id, event, data) do
    Repo.query!("SELECT pg_advisory_xact_lock($1)", [@lock])
    {prev, seq} = last()

    entry = %IntentEntry{
      seq: seq + 1,
      treatment_id: treatment_id,
      event: clean(event),
      data: stringify(data),
      at: DateTime.utc_now(),
      prev_hash: prev,
      alg: @keyed
    }

    reply = Repo.insert(%{entry | hash: hash(key!(), prev, entry)})

    case reply do
      {:ok, e} ->
        Logger.info("intent log head seq=#{e.seq} hash=#{Base.encode16(e.hash, case: :lower)}")
        reply

      {:error, _} ->
        Repo.rollback(reply)
    end
  end

  # Read from the database each time: the log may have been appended to by a
  # previous run of the healer.
  defp last do
    case Repo.one(
           from e in IntentEntry, order_by: [desc: e.seq], limit: 1, select: {e.hash, e.seq}
         ) do
      nil -> {@genesis, 0}
      head -> head
    end
  end

  defp hash(key, prev, e) do
    canonical =
      Jason.encode!([e.seq, e.treatment_id, e.event, sorted(e.data), DateTime.to_iso8601(e.at)])

    case e.alg do
      @keyed -> :crypto.mac(:hmac, :sha384, key, prev <> canonical)
      # Entries from before the key: verified with the old, unkeyed rule.
      "sha384" -> :crypto.hash(:sha384, prev <> canonical)
      _ -> <<>>
    end
  end

  # JSON maps have no order; sort keys so the hash is stable after a round
  # trip through the database.
  defp sorted(%{} = map), do: map |> Enum.sort() |> Enum.map(fn {k, v} -> [k, sorted(v)] end)
  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(other), do: other

  # Entry data can carry strings a probe sent (a treatment result's detail):
  # every string is made storable (valid UTF-8, no NUL, which Postgres text
  # refuses) and capped at @max_string bytes, keys included. The executor caps
  # what a probe sends tighter still, before it gets here.
  defp stringify(%{} = map),
    do: Map.new(map, fn {k, v} -> {clean(to_string(k)), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)

  defp stringify(atom) when is_atom(atom) and atom not in [nil, true, false],
    do: clean(Atom.to_string(atom))

  defp stringify(s) when is_binary(s), do: clean(s)
  defp stringify(f) when is_float(f), do: canonical(f)
  defp stringify(n) when is_number(n) or is_boolean(n) or is_nil(n), do: n
  defp stringify(other), do: clean(inspect(other, limit: 20))

  @doc false
  # A float as jsonb gives it back, so what is hashed is what is stored:
  # jsonb has no negative zero, and turns a whole float written with an
  # exponent (1.0e20) into an integer.
  @spec canonical(float()) :: number()
  def canonical(f) when is_float(f) do
    cond do
      f == 0 -> 0.0
      f == trunc(f) and Jason.encode!(f) =~ "e" -> trunc(f)
      true -> f
    end
  end

  # Bytes, not graphemes: one grapheme can be a base character and any
  # number of combining marks.
  @max_string 2_000

  @doc false
  @spec clean(binary()) :: binary()
  def clean(s) when is_binary(s), do: LogText.cap(s, @max_string)
end
