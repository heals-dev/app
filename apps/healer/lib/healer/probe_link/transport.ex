defmodule Healer.ProbeLink.Transport do
  @moduledoc """
  The probe link's Ranch transport under TLS: `:ranch_ssl`, with a bound on
  the TLS handshakes one remote address may have unfinished at a time.

  Until its handshake is done, a connection takes one of the endpoint's
  `max_connections` slots, and anyone who can reach the port can open one
  and send nothing. Ranch ends a handshake not done within
  `handshake_timeout_ms` (config `:probe_link`, default #{3_000}), and one
  address may have at most `max_handshakes_per_address` (default #{128})
  unfinished at once; a connection past it is closed before its handshake
  starts. An IPv6 address counts by its /64, which one host usually holds
  whole. Finished connections don't count: probes behind one NAT address
  share it (their certificates have limits of their own,
  `Healer.ProbeLink.Connections`).

  Every other function is `:ranch_ssl`'s.
  """

  import Bitwise, only: [>>>: 2, &&&: 2]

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
    case admit(socket) do
      {:ok, key} ->
        result = :ranch_ssl.handshake(socket, opts, timeout)
        if key, do: Registry.unregister(@registry, key)
        result

      :refused ->
        {:error, :too_many_handshakes}
    end
  end

  @doc false
  # A refused connection's handshake never started, and ssl can't close a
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

  # Register first, then count, and take it back if over: concurrent
  # handshakes can't all see room. The entry goes with the process.
  defp admit(socket) do
    case :ranch_ssl.peername(socket) do
      {:ok, {ip, _port}} ->
        key = address(ip)
        {:ok, _} = Registry.register(@registry, key, nil)

        if length(Registry.lookup(@registry, key)) > max() do
          Registry.unregister(@registry, key)
          :refused
        else
          {:ok, key}
        end

      _ ->
        {:ok, nil}
    end
  end

  @doc false
  # The key an address counts under: an IPv4 address, or an IPv6 /64.
  def address({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: address({hi >>> 8, hi &&& 255, lo >>> 8, lo &&& 255})

  def address({_, _, _, _} = ip), do: ip
  def address({a, b, c, d, _, _, _, _}), do: {:v6, a, b, c, d}

  defp max do
    :healer
    |> Application.fetch_env!(:probe_link)
    |> Keyword.get(:max_handshakes_per_address, 128)
  end
end
