defmodule Healer.Approvals.OIDC.Keys do
  @moduledoc """
  Each configured issuer's signing keys, found through its discovery document
  (`<issuer>/.well-known/openid-configuration`, whose `issuer` must be the
  configured one exactly) and its `jwks_uri` (`Healer.Approvals.OIDC.HTTP`:
  TLS 1.3, pinned CA optional, no redirects, 64 KiB at most).

  Kept in a protected ETS table, read without a call. Bounded:

    * at most `max_keys` (32) keys in a JWKS; a larger one is refused and the
      keys already held are kept;
    * keys are read again after `jwks_ttl_ms` (1 hour), or when a token names
      a `kid` the table doesn't hold (the issuer rotated its keys), but at
      most once per `jwks_min_refresh_ms` (1 minute) per issuer, so tokens
      with made-up `kid`s can't make the healer hammer the issuer;
    * when the issuer can't be reached, the keys already held keep working
      for `jwks_max_stale_ms` (24 hours) after they were fetched, then
      nothing does.

  One process starts the fetches, so a burst of tokens with an unknown `kid`
  makes one fetch per issuer, not many. Each fetch runs in a task of its own,
  within one deadline (twice `http_timeout_ms`, shorter than a caller
  waits): a slow issuer delays only the callers that need its keys, never
  those of another issuer. A caller whose fetch fails or runs out of time
  gets the keys already held, while not too old.
  """
  use GenServer

  require Logger

  alias Healer.Approvals.OIDC.{HTTP, JWT}
  alias Healer.LogText

  @table __MODULE__

  @defaults [
    jwks_ttl_ms: 3_600_000,
    jwks_min_refresh_ms: 60_000,
    jwks_max_stale_ms: 86_400_000,
    max_keys: 32,
    http_timeout_ms: 5_000,
    max_body: 65_536
  ]

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The JWK that verifies a token from `provider` with header `kid` (or none)
  and `alg`: `{:ok, jwk}` or `{:error, why}`. Without a `kid`, the issuer
  must have exactly one key that fits `alg`.
  """
  @spec key(map(), String.t() | nil, String.t()) :: {:ok, map()} | {:error, term()}
  def key(%{issuer: issuer} = provider, kid, alg) when is_nil(kid) or is_binary(kid) do
    case lookup(issuer) do
      {keys, fetched} when is_list(keys) ->
        if now() - fetched < cfg(:jwks_ttl_ms),
          do: pick(keys, kid, alg) || refresh_pick(provider, kid, alg),
          else: refresh_pick(provider, kid, alg)

      nil ->
        refresh_pick(provider, kid, alg)
    end
  end

  def key(_provider, _kid, _alg), do: {:error, :bad_kid}

  @doc """
  Like `key/3`, from the keys already held only (while not older than
  `jwks_max_stale_ms`): never fetches, never waits. `{:ok, jwk}` or
  `:error`. For a check that must cost nothing beyond a signature (the
  approvals API proving a token past its address's limit).
  """
  @spec cached_key(map(), String.t() | nil, String.t()) :: {:ok, map()} | :error
  def cached_key(%{issuer: issuer}, kid, alg) when is_nil(kid) or is_binary(kid) do
    with {keys, fetched} when is_list(keys) <- lookup(issuer),
         true <- now() - fetched < cfg(:jwks_max_stale_ms),
         {:ok, jwk} <- pick(keys, kid, alg) do
      {:ok, jwk}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  def cached_key(_provider, _kid, _alg), do: :error

  defp refresh_pick(%{issuer: issuer} = provider, kid, alg) do
    timeout = deadline_ms() + 1_000

    reply =
      try do
        GenServer.call(__MODULE__, {:refresh, provider}, timeout)
      catch
        :exit, _ -> held(issuer, now(), :timeout)
      end

    case reply do
      {:ok, keys} -> pick(keys, kid, alg) || {:error, :unknown_key}
      {:error, _} = error -> error
    end
  end

  # One fetch (discovery, then JWKS) may take this long in all.
  defp deadline_ms, do: 2 * cfg(:http_timeout_ms)

  defp pick(keys, nil, alg) do
    case Enum.filter(keys, &JWT.fits?(&1, alg)) do
      [jwk] -> {:ok, jwk}
      _ -> nil
    end
  end

  defp pick(keys, kid, alg) do
    case Enum.find(keys, &(&1["kid"] == kid)) do
      nil -> nil
      jwk -> if JWT.fits?(jwk, alg), do: {:ok, jwk}, else: {:error, :key_does_not_fit}
    end
  end

  @doc """
  Reads the issuer's keys again in the background, unless they were tried
  within `jwks_min_refresh_ms`: at start, and when a token past its
  address's limit finds no key held for it (`cached_key/3`), so the next
  one can be proven.
  """
  @spec warm(map()) :: :ok
  def warm(%{issuer: _} = provider), do: GenServer.cast(__MODULE__, {:warm, provider})

  @doc false
  # Tests: forget every key and every fetch.
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    {:ok, %{tries: %{}, fetching: %{}}}
  end

  @impl true
  def handle_call(:reset, _from, s) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, %{s | tries: %{}}}
  end

  def handle_call({:refresh, p}, from, s) do
    case refresh(s, p, [from]) do
      {:fetching, s} -> {:noreply, s}
      {:too_soon, s} -> {:reply, held(p.issuer, now(), :refresh_too_soon), s}
    end
  end

  @impl true
  def handle_cast({:warm, p}, s), do: {:noreply, s |> refresh(p, []) |> elem(1)}

  # A fetch of the issuer's keys for `waiting` callers: joined if one runs,
  # refused within jwks_min_refresh_ms of the last try, else started.
  defp refresh(s, %{issuer: issuer} = p, waiting) do
    now = now()
    last = s.tries[issuer]

    cond do
      Map.has_key?(s.fetching, issuer) ->
        {:fetching, update_in(s.fetching[issuer].waiting, &(waiting ++ &1))}

      last && now - last < cfg(:jwks_min_refresh_ms) ->
        {:too_soon, s}

      true ->
        {pid, ref} = spawn_monitor(fn -> exit({:fetched, safe_fetch(p)}) end)
        timer = Process.send_after(self(), {:deadline, ref}, deadline_ms())
        fetch = %{pid: pid, ref: ref, timer: timer, started: now, waiting: waiting}

        {:fetching,
         %{s | tries: Map.put(s.tries, issuer, now), fetching: Map.put(s.fetching, issuer, fetch)}}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, s) do
    case Enum.find(s.fetching, fn {_issuer, f} -> f.ref == ref end) do
      nil ->
        {:noreply, s}

      {issuer, f} ->
        Process.cancel_timer(f.timer)

        result =
          case reason do
            {:fetched, result} -> result
            other -> {:error, {:fetch_failed, other}}
          end

        {:noreply, done(s, issuer, f, result)}
    end
  end

  def handle_info({:deadline, ref}, s) do
    case Enum.find(s.fetching, fn {_issuer, f} -> f.ref == ref end) do
      nil ->
        {:noreply, s}

      {issuer, f} ->
        Process.demonitor(ref, [:flush])
        Process.exit(f.pid, :kill)
        {:noreply, done(s, issuer, f, {:error, :timeout})}
    end
  end

  defp done(s, issuer, f, result) do
    reply =
      case result do
        {:ok, keys} ->
          :ets.insert(@table, {issuer, keys, f.started})
          {:ok, keys}

        {:error, why} ->
          Logger.warning(
            "approvals: could not read the signing keys of OIDC issuer #{LogText.quoted(issuer)}: " <>
              LogText.quoted(inspect(why))
          )

          held(issuer, now(), why)
      end

    Enum.each(f.waiting, &GenServer.reply(&1, reply))
    %{s | fetching: Map.delete(s.fetching, issuer)}
  end

  defp safe_fetch(p) do
    fetch(p)
  rescue
    e -> {:error, {:fetch_failed, Exception.message(e)}}
  end

  # The keys already held, while not too old.
  defp held(issuer, now, why) do
    case lookup(issuer) do
      {keys, fetched} when is_list(keys) ->
        if now - fetched < cfg(:jwks_max_stale_ms), do: {:ok, keys}, else: {:error, why}

      nil ->
        {:error, why}
    end
  end

  defp lookup(issuer) do
    case :ets.lookup(@table, issuer) do
      [{^issuer, keys, fetched}] -> {keys, fetched}
      [] -> nil
    end
  end

  @doc false
  # The issuer's discovery document, then its JWKS.
  def fetch(%{issuer: issuer} = p) do
    http = [ca_file: p[:ca_file], timeout_ms: cfg(:http_timeout_ms), max_body: cfg(:max_body)]
    discovery = String.trim_trailing(issuer, "/") <> "/.well-known/openid-configuration"

    with {:ok, doc} <- HTTP.get_json(discovery, http),
         :ok <- same_issuer(doc["issuer"], issuer),
         {:ok, jwks_uri} <- jwks_uri(doc["jwks_uri"], issuer),
         {:ok, jwks} <- HTTP.get_json(jwks_uri, http) do
      keys(jwks["keys"])
    end
  end

  defp same_issuer(issuer, issuer), do: :ok
  defp same_issuer(_other, _issuer), do: {:error, :issuer_mismatch}

  # The JWKS over https when the issuer is (plain http only for a loopback
  # test IdP).
  defp jwks_uri(uri, issuer) when is_binary(uri) do
    with {:ok, %URI{scheme: scheme}} <- HTTP.allowed(uri),
         true <- scheme == "https" or not String.starts_with?(issuer, "https:") do
      {:ok, uri}
    else
      _ -> {:error, :insecure_jwks_uri}
    end
  end

  defp jwks_uri(_uri, _issuer), do: {:error, :no_jwks_uri}

  defp keys(list) when is_list(list) do
    if length(list) <= cfg(:max_keys),
      do: {:ok, Enum.filter(list, &(is_map(&1) and &1["use"] in [nil, "sig"]))},
      else: {:error, :too_many_keys}
  end

  defp keys(_list), do: {:error, :no_keys}

  defp now, do: System.monotonic_time(:millisecond)

  @doc false
  def cfg(key) do
    oidc = Application.get_env(:healer, :approvals, [])[:oidc] || []
    Keyword.get(oidc, key, @defaults[key])
  end
end
