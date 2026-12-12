defmodule Healer.HTTP.Listener do
  @moduledoc """
  The Thousand Island transport of the approvals API and of HTTP ingest
  (`Healer.HTTP.Listener.TCP`, `Healer.HTTP.Listener.SSL`): the plain TCP or
  TLS transport, with two bounds taken when a connection is accepted,
  before a byte of it is read (and before its TLS handshake):

    * one remote address may hold at most `max_connections_per_address`
      connections of the listener at once (config `:approvals_api` and
      `:http_ingest`); a connection past it is closed at once. IPv6
      addresses count by their /64, the block one host usually has, and
      also by each wider prefix in `max_connections_per_ipv6_prefix`
      (default: a /56 and a /48, each a small multiple of one /64's share
      and well below the listener's `max_connections`), so one client's
      ordinary /56 or /48 delegation can't take the whole listener. The
      entries in `Healer.HTTP.ConnectionRegistry` live exactly as long as
      the connection's process.
    * the connection's first request must be in, headers and body, within
      `request_timeout_ms` (`Healer.HTTP.Watchdog`).
    * under TLS, the rate of new handshakes from the address and in all
      (`Healer.HandshakeRate`, in the listener's config); a connection past
      it is closed before its handshake starts.

  Without them one client could hold every connection of the listener with
  a byte every few seconds: Bandit's `read_timeout` bounds only the silence
  between two reads, and the routers' own limits run once a request's
  headers are in.

  The share is counted per remote address, before any credential is read.
  A connection from a trusted proxy (`trusted_proxies`,
  `Healer.HTTP.Forwarded`) is not held to it: its clients would all share
  the proxy's address, and one client holding that share with slow
  requests would refuse the others' (approvers' included: approve, deny,
  the kill switch). Such a connection counts only toward
  `max_connections_per_proxy` (if set) and the listener's
  `max_connections`; each request on it then holds a share of its client's
  connections, counted under the client's address from the forwarding
  header (`Healer.HTTP.Forwarded`), until it is answered. Without
  `trusted_proxies`, or behind a tunnel that writes no forwarding header,
  every client behind it still shares one address's connections, and the
  proxy must itself limit connections per client and buffer each request
  before passing it on.

  The listener's name rides in the transport options (`heals_listener:`),
  taken out before the socket is opened.
  """

  alias Healer.HandshakeRate
  alias Healer.HTTP.{Forwarded, Watchdog}

  @registry Healer.HTTP.ConnectionRegistry
  @defaults %{approvals_api: 32, http_ingest: 128}
  @prefix_defaults %{
    approvals_api: [{56, 64}, {48, 128}],
    http_ingest: [{56, 256}, {48, 512}]
  }

  @doc "Transport options that name `listener` to this transport."
  @spec options(atom()) :: keyword()
  def options(listener), do: [heals_listener: listener]

  @doc false
  def listen(inner, port, opts) do
    {listener, opts} = Keyword.pop(opts, :heals_listener)

    with {:ok, socket} <- inner.listen(port, opts) do
      {:ok, {_ip, bound}} = inner.sockname(socket)
      :persistent_term.put({__MODULE__, bound}, listener)
      {:ok, socket}
    end
  end

  @doc false
  def handshake(inner, socket, timeout) do
    with {:ok, {_ip, port}} <- inner.sockname(socket),
         {:ok, {ip, _port}} <- inner.peername(socket),
         listener = :persistent_term.get({__MODULE__, port}, nil),
         :ok <- admit_peer(listener, ip),
         :ok <- handshake_rate(inner, listener, ip) do
      Watchdog.arm(listener)
      inner.handshake(socket, timeout)
    end
  end

  # Under TLS, the rate of new handshakes (`Healer.HandshakeRate`): a trusted
  # proxy's connections take only the listener's token.
  defp handshake_rate(inner, listener, ip) do
    cond do
      listener == nil or not inner.secure?() -> :ok
      HandshakeRate.take(listener, rate_key(listener, ip)) -> :ok
      true -> {:error, :too_many_handshakes}
    end
  end

  defp rate_key(listener, ip), do: if(Forwarded.proxy?(listener, ip), do: nil, else: address(ip))

  @doc """
  Counts this process's connection from `ip` toward `listener`'s share for
  that address: `:ok`, or `{:error, :too_many_connections}` past it.
  Register first, then count: connections accepted at once can't all see
  room.
  """
  @spec admit(atom() | nil, :inet.ip_address()) :: :ok | {:error, :too_many_connections}
  def admit(nil, _ip), do: :ok
  def admit(listener, ip), do: take(limits(listener, ip))

  @doc """
  Gives back the share of `ip` the calling process holds on `listener`
  (one `admit/2`).
  """
  @spec release(atom(), :inet.ip_address()) :: :ok
  def release(listener, ip) do
    Enum.each(limits(listener, ip), fn {key, _} -> Registry.unregister(@registry, key) end)
  end

  # A connection at accept: a trusted proxy's counts toward
  # `max_connections_per_proxy` only (if set); its requests count under
  # their clients' addresses (`Healer.HTTP.Forwarded`).
  defp admit_peer(listener, ip) do
    cond do
      not Forwarded.proxy?(listener, ip) ->
        admit(listener, ip)

      max = config(listener)[:max_connections_per_proxy] ->
        take([{{listener, {:proxy, address(ip)}}, max}])

      true ->
        :ok
    end
  end

  @doc "The connections trusted proxy `ip` holds on `listener` now."
  @spec count_proxy(atom(), :inet.ip_address()) :: non_neg_integer()
  def count_proxy(listener, ip),
    do: length(Registry.lookup(@registry, {listener, {:proxy, address(ip)}}))

  defp limits(listener, ip) do
    [{{listener, address(ip)}, max(listener)}] ++
      for {bits, max} <- prefix_limits(listener, ip), do: {{listener, prefix(ip, bits)}, max}
  end

  defp config(listener), do: Application.get_env(:healer, listener, [])

  defp take(limits) do
    Enum.each(limits, fn {key, _} -> {:ok, _} = Registry.register(@registry, key, nil) end)

    if Enum.any?(limits, fn {key, max} -> length(Registry.lookup(@registry, key)) > max end) do
      Enum.each(limits, fn {key, _} -> Registry.unregister(@registry, key) end)
      {:error, :too_many_connections}
    else
      :ok
    end
  end

  # The wider IPv6 prefixes `ip` also counts under (none for IPv4, mapped
  # or not).
  defp prefix_limits(_listener, {0, 0, 0, 0, 0, 0xFFFF, _, _}), do: []
  defp prefix_limits(listener, {_, _, _, _, _, _, _, _}), do: configured_prefixes(listener)
  defp prefix_limits(_listener, _ip), do: []

  defp configured_prefixes(listener) do
    Application.get_env(:healer, listener, [])[:max_connections_per_ipv6_prefix] ||
      @prefix_defaults[listener]
  end

  @doc "The key of `ip`'s IPv6 prefix of `bits` bits."
  @spec prefix(:inet.ip6_address(), 0..128) :: {:v6, 0..128, non_neg_integer()}
  def prefix(ip, bits) do
    int =
      ip
      |> Tuple.to_list()
      |> Enum.reduce(0, fn part, acc -> Bitwise.bor(Bitwise.bsl(acc, 16), part) end)

    {:v6, bits, Bitwise.bsr(int, 128 - bits)}
  end

  @doc "The connections `ip`'s IPv6 prefix of `bits` bits holds on `listener` now."
  @spec count_prefix(atom(), :inet.ip6_address(), 0..128) :: non_neg_integer()
  def count_prefix(listener, ip, bits),
    do: length(Registry.lookup(@registry, {listener, prefix(ip, bits)}))

  @doc "The connections `ip` holds on `listener` now."
  @spec count(atom(), :inet.ip_address()) :: non_neg_integer()
  def count(listener, ip), do: length(Registry.lookup(@registry, {listener, address(ip)}))

  @doc "The address a connection counts under: IPv4, or an IPv6 /64."
  @spec address(:inet.ip_address()) :: tuple()
  def address({0, 0, 0, 0, 0, 0xFFFF, ab, cd}),
    do: {Bitwise.bsr(ab, 8), Bitwise.band(ab, 0xFF), Bitwise.bsr(cd, 8), Bitwise.band(cd, 0xFF)}

  def address({a, b, c, d, _, _, _, _}), do: {a, b, c, d, 0, 0, 0, 0}
  def address(ip), do: ip

  @doc "How many connections one address may hold on `listener`."
  @spec max(atom()) :: pos_integer()
  def max(listener),
    do:
      Application.get_env(:healer, listener, [])[:max_connections_per_address] ||
        @defaults[listener]

  defmacro __using__(inner) do
    quote bind_quoted: [inner: inner, listener: __MODULE__] do
      @behaviour ThousandIsland.Transport

      @impl true
      def listen(port, opts), do: unquote(listener).listen(unquote(inner), port, opts)

      @impl true
      def handshake(socket), do: handshake(socket, :infinity)

      @impl true
      def handshake(socket, timeout),
        do: unquote(listener).handshake(unquote(inner), socket, timeout)

      @impl true
      defdelegate accept(socket), to: inner
      @impl true
      defdelegate upgrade(socket, opts), to: inner
      @impl true
      defdelegate controlling_process(socket, pid), to: inner
      @impl true
      defdelegate recv(socket, length, timeout), to: inner
      @impl true
      defdelegate send(socket, data), to: inner
      @impl true
      defdelegate sendfile(socket, filename, offset, length), to: inner
      @impl true
      defdelegate getopts(socket, options), to: inner
      @impl true
      defdelegate setopts(socket, options), to: inner
      @impl true
      defdelegate shutdown(socket, way), to: inner
      @impl true
      defdelegate close(socket), to: inner
      @impl true
      defdelegate sockname(socket), to: inner
      @impl true
      defdelegate peername(socket), to: inner
      @impl true
      defdelegate peercert(socket), to: inner
      @impl true
      defdelegate secure?(), to: inner
      @impl true
      defdelegate getstat(socket), to: inner
      @impl true
      defdelegate negotiated_protocol(socket), to: inner
      @impl true
      defdelegate connection_information(socket), to: inner
    end
  end
end

defmodule Healer.HTTP.Listener.TCP do
  @moduledoc "Plain TCP, with `Healer.HTTP.Listener`'s bounds."
  use Healer.HTTP.Listener, ThousandIsland.Transports.TCP
end

defmodule Healer.HTTP.Listener.SSL do
  @moduledoc "TLS, with `Healer.HTTP.Listener`'s bounds, taken before the handshake."
  use Healer.HTTP.Listener, ThousandIsland.Transports.SSL
end
