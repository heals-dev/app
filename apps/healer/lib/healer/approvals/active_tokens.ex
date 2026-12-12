defmodule Healer.Approvals.ActiveTokens do
  @moduledoc """
  The ids of the active personal-token credentials, and the identities
  (`<issuer>|<sub>`) of the active OIDC links, of enabled approvers, held in
  memory: the approvals API asks it whether a token past its address's limit
  names a real credential, with no lookup that a flood of made-up ids could
  use up (`Healer.Approvals.Router`), and gives an OIDC token claiming a
  linked identity that identity's own proof bucket, also before it has
  signed in since the start.

  Loaded at start, and again at once when this node issues or revokes a
  token or disables an approver (`changed/0`). A token issued by another
  node (`mix healer.approvers` runs in its own) is found by the reload a
  miss makes, at most once a second in all: made-up ids cost at most that
  one query a second, and can't keep a real credential out for longer.

  Bounded: one active token per approver (issuing one revokes the older),
  and approvers are bounded (`Healer.Approvals.Approvers`); at most
  #{100_000} ids are read.
  """
  use GenServer

  import Ecto.Query

  alias Healer.Approvals.{Approver, Credential}
  alias Healer.Repo

  @table __MODULE__
  @reload_ms 1_000
  @max_ids 100_000

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Whether `cred` is the id of an active personal token: in the set, or in
  it after a reload (if none ran in the last second).
  """
  @spec active?(String.t() | {:oidc, String.t()}) :: boolean()
  def active?(cred) when is_binary(cred) or is_tuple(cred) do
    :ets.member(@table, cred) or GenServer.call(__MODULE__, {:miss, cred})
  rescue
    ArgumentError -> false
  catch
    :exit, _ -> false
  end

  @doc """
  Whether `identity` (`<issuer>|<sub>`) is that of an active OIDC link: in
  the set, or in it after a reload (if none ran in the last second).
  """
  @spec oidc_linked?(String.t()) :: boolean()
  def oidc_linked?(identity) when is_binary(identity), do: active?({:oidc, identity})

  @doc "Reads the set again now (a token issued or revoked here); a no-op where not running."
  @spec changed() :: :ok
  def changed do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, :reload)
    :ok
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, %{loaded: nil}, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, s), do: {:noreply, load(s)}

  @impl true
  def handle_call(:reload, _from, s), do: {:reply, :ok, load(s)}

  def handle_call({:miss, cred}, _from, s) do
    s = if stale?(s), do: load(s), else: s
    {:reply, :ets.member(@table, cred), s}
  end

  defp stale?(%{loaded: nil}), do: true
  defp stale?(%{loaded: at}), do: now() - at >= @reload_ms

  defp load(s) do
    ids =
      Repo.all(
        from c in Credential,
          join: a in Approver,
          on: a.id == c.approver_id,
          where: c.method in ["token", "oidc"] and is_nil(c.revoked_at) and is_nil(a.disabled_at),
          limit: @max_ids,
          select: {c.method, c.id, c.subject}
      )

    :ets.delete_all_objects(@table)

    :ets.insert(
      @table,
      for(
        {method, id, subject} <- ids,
        method == "token" or is_binary(subject),
        do: {key(method, id, subject)}
      )
    )

    %{s | loaded: now()}
  rescue
    # No database (yet): the set stays as it was, and a miss tries again
    # after a second.
    _ -> %{s | loaded: now()}
  end

  defp key("token", id, _subject), do: id
  defp key("oidc", _id, subject), do: {:oidc, subject}

  defp now, do: System.monotonic_time(:millisecond)
end
