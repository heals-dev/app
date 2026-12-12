defmodule Healer.ProbeLink.Transport do
  @moduledoc """
  The probe link's Ranch transport under TLS: `:ranch_ssl`, with a bound on
  the TLS handshakes one remote address may have unfinished at a time.

  Until its handshake is done, a connection takes one of the endpoint's
  `max_connections` slots, and anyone who can reach the port can open one
  and send nothing. Ranch ends a handshake not done within
  `handshake_timeout_ms` (config `:probe_link`, default #{3_000}), and one
  address may have at most `max_handshakes_per_address` (default #{128})
  unfinished at once. A connection past it closes that address's oldest
  unfinished handshake, not itself: a probe's handshake takes a few round
  trips, so stalled connections sharing its address (pods behind one SNAT
  address or one node prefix) can't keep it out. An IPv6 address counts by
  its first `handshake_ipv6_prefix` bits (default #{64}; 128 counts each
  address alone, for nodes whose pods share a /64). Finished connections
  don't count: probes behind one NAT address share it (their certificates
  have limits of their own, `Healer.ProbeLink.Connections`, checked here
  once the handshake is done).

  Every other function is `:ranch_ssl`'s.
  """

  import Bitwise, only: [>>>: 2, <<<: 2, &&&: 2, |||: 2]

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
    key = admit(socket)
    result = :ranch_ssl.handshake(socket, opts, timeout)
    if key, do: Registry.unregister(@registry, key)
    finished(result)
  end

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

  # Register first, then count: past the share, the oldest of the others
  # are ended (`{:shutdown, _}`: Ranch doesn't log it). Concurrent ones
  # pick the same oldest, so the count comes back to the share. The entry
  # goes with the process.
  defp admit(socket) do
    case :ranch_ssl.peername(socket) do
      {:ok, {ip, _port}} ->
        cfg = Application.fetch_env!(:healer, :probe_link)
        key = address(ip, Keyword.get(cfg, :handshake_ipv6_prefix, 64))
        {:ok, _} = Registry.register(@registry, key, :erlang.unique_integer([:monotonic]))
        evict(key, Keyword.get(cfg, :max_handshakes_per_address, 128))
        key

      _ ->
        nil
    end
  end

  defp evict(key, max) do
    entries = Registry.lookup(@registry, key)
    over = length(entries) - max

    if over > 0 do
      me = self()

      entries
      |> Enum.reject(fn {pid, _} -> pid == me end)
      |> Enum.sort_by(fn {_pid, at} -> at end)
      |> Enum.take(over)
      |> Enum.each(fn {pid, _} -> Process.exit(pid, {:shutdown, :handshake_evicted}) end)
    end
  end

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
