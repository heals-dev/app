defmodule Healer.ProbeLink.Transport do
  @moduledoc """
  The probe link's Ranch transport under TLS: `:ranch_ssl`, with bounds on
  the TLS handshakes left unfinished at a time.

  Until its handshake is done, a connection takes one of the endpoint's
  `max_connections` slots, and anyone who can reach the port can open one
  and send nothing. Ranch ends a handshake not done within
  `handshake_timeout_ms` (config `:probe_link`, default #{3_000}), and at
  once there may be unfinished at most:

    * `max_handshakes_per_address` (default #{128}) from one remote
      address. An IPv6 address counts by its first `handshake_ipv6_prefix`
      bits (default #{64}; 128 counts each address alone, for nodes whose
      pods share a /64);
    * for each `{bits, max}` in `max_handshakes_per_ipv6_prefix` (default
      a /56 and a /48: `[{56, 256}, {48, 512}]`), `max` from one IPv6
      prefix of `bits` bits, so one client's ordinary /56 or /48
      delegation can't take the endpoint;
    * `max_handshakes` (default an eighth of `max_connections`) in all, so
      many addresses together can't take every slot either.

  A connection past any of them closes the oldest unfinished handshake
  under that bound, not itself: a probe's handshake takes a few round
  trips, so stalled connections sharing its address (pods behind one SNAT
  address or one node prefix), or anywhere, can't keep it out. Finished
  connections don't count: probes behind one NAT address share it (their
  certificates have limits of their own, `Healer.ProbeLink.Connections`,
  checked here once the handshake is done).

  Before any of that, a new connection takes its tokens from the rate of
  new handshakes (`Healer.HandshakeRate`: from one address, as
  `max_handshakes_per_address` counts it, and in all); past either it is
  closed before its handshake starts, and no other handshake is ended for
  it.

  Every other function is `:ranch_ssl`'s.
  """

  import Bitwise, only: [>>>: 2, <<<: 2, &&&: 2, |||: 2]

  alias Healer.HandshakeRate
  alias Healer.ProbeLink.Connections

  @registry Healer.HandshakeRegistry

  for {name, arity} <- :ranch_ssl.module_info(:exports),
      name not in [:module_info, :handshake, :close] do
    args = Macro.generate_arguments(arity, __MODULE__)
    @doc false
    def unquote(name)(unquote_splicing(args)),
      do: :ranch_ssl.unquote(name)(unquote_splicing(args))
  end

  @doc false
  def handshake(socket, timeout), do: handshake(socket, [], timeout)

  @doc false
  def handshake(socket, opts, timeout) do
    peer =
      case :ranch_ssl.peername(socket) do
        {:ok, {ip, _port}} -> ip
        _ -> nil
      end

    if HandshakeRate.take(:probe_link, peer && address(peer, ipv6_prefix())) do
      keys = if peer, do: admit(peer), else: []
      result = :ranch_ssl.handshake(socket, opts, timeout)
      Enum.each(keys, &Registry.unregister(@registry, &1))
      finished(result)
    else
      # Ranch closes the socket (`close/1`) and ends the process quietly.
      {:error, :too_many_handshakes}
    end
  end

  defp ipv6_prefix,
    do: Keyword.get(Application.fetch_env!(:healer, :probe_link), :handshake_ipv6_prefix, 64)

  # The client has proved its key: its certificate's share is checked now.
  # Past it, Ranch closes the connection.
  defp finished({:ok, ssl} = result) do
    case Connections.finished(ssl) do
      :ok -> result
      error -> error
    end
  end

  defp finished(other), do: other

  @doc false
  # A connection whose handshake never started, and ssl can't close a
  # socket in that state ({:error, :notsup_on_transport_accept_socket}):
  # Ranch would crash on it, and log every refusal.
  def close(socket) do
    case :ranch_ssl.close(socket) do
      {:error, :notsup_on_transport_accept_socket} -> abort(socket)
      other -> other
    end
  end

  # Starts the handshake with no time to finish it: ssl then closes the socket.
  defp abort(socket) do
    _ = :ssl.handshake(socket, 0)
    :ok
  end

  @doc false
  # Counts the calling process's handshake from `ip` under each of its
  # bounds (`handshake/3`), and returns the keys. Register first, then
  # count: past a bound, the oldest of the others under it are ended
  # (`{:shutdown, _}`: Ranch doesn't log it). Concurrent ones pick the same
  # oldest, so the count comes back to the bound. The entries go with the
  # process.
  @spec admit(:inet.ip_address()) :: [term()]
  def admit(ip) do
    cfg = Application.fetch_env!(:healer, :probe_link)

    limits =
      [
        {address(ip, Keyword.get(cfg, :handshake_ipv6_prefix, 64)),
         Keyword.get(cfg, :max_handshakes_per_address, 128)},
        {:all, max_handshakes(cfg)}
      ] ++ for {bits, max} <- prefix_limits(cfg, ip), do: {{:prefix, address(ip, bits)}, max}

    at = :erlang.unique_integer([:monotonic])
    Enum.each(limits, fn {key, _} -> {:ok, _} = Registry.register(@registry, key, at) end)
    Enum.each(limits, fn {key, max} -> evict(key, max) end)
    Enum.map(limits, &elem(&1, 0))
  end

  defp max_handshakes(cfg) do
    cfg[:max_handshakes] || max(div(Keyword.get(cfg, :max_connections, 16_384), 8), 1)
  end

  # The wider IPv6 prefixes `ip` also counts under (none for IPv4, mapped
  # or not), as `Healer.HTTP.Listener` counts them.
  defp prefix_limits(_cfg, {0, 0, 0, 0, 0, 0xFFFF, _, _}), do: []

  defp prefix_limits(cfg, {_, _, _, _, _, _, _, _}),
    do: Keyword.get(cfg, :max_handshakes_per_ipv6_prefix, [{56, 256}, {48, 512}])

  defp prefix_limits(_cfg, _ip), do: []

  defp evict(key, max) do
    entries = Registry.lookup(@registry, key)
    over = length(entries) - max

    if over > 0 do
      me = self()

      entries
      |> Enum.reject(fn {pid, _} -> pid == me end)
      |> oldest(over)
      |> Enum.each(fn {pid, _} -> Process.exit(pid, {:shutdown, :handshake_evicted}) end)
    end
  end

  # Usually one: no need to sort them all.
  defp oldest([], _n), do: []
  defp oldest(entries, 1), do: [Enum.min_by(entries, fn {_pid, at} -> at end)]
  defp oldest(entries, n), do: entries |> Enum.sort_by(fn {_pid, at} -> at end) |> Enum.take(n)

  @doc false
  # The key an address counts under: an IPv4 address, or the first
  # `prefix` bits of an IPv6 one.
  def address(ip, prefix \\ 64)

  def address({0, 0, 0, 0, 0, 0xFFFF, hi, lo}, _prefix),
    do: {hi >>> 8, hi &&& 255, lo >>> 8, lo &&& 255}

  def address({_, _, _, _} = ip, _prefix), do: ip

  def address({_, _, _, _, _, _, _, _} = ip, prefix) when prefix in 0..128 do
    bits = ip |> Tuple.to_list() |> Enum.reduce(0, fn part, acc -> acc <<< 16 ||| part end)
    {:v6, prefix, bits >>> (128 - prefix)}
  end
end
