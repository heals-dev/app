defmodule Healer.HTTP.Listener do
  @moduledoc """
  The Thousand Island transport of the approvals API and of HTTP ingest
  (`Healer.HTTP.Listener.TCP`, `Healer.HTTP.Listener.SSL`): the plain TCP or
  TLS transport, with two bounds taken when a connection is accepted,
  before a byte of it is read (and before its TLS handshake):

    * one remote address may hold at most `max_connections_per_address`
      connections of the listener at once (config `:approvals_api` and
      `:http_ingest`); a connection past it is closed at once. IPv6
      addresses count by their /64, the block one host usually has. The
      entry in `Healer.HTTP.ConnectionRegistry` lives exactly as long as the
      connection's process.
    * the connection's first request must be in, headers and body, within
      `request_timeout_ms` (`Healer.HTTP.Watchdog`).

  Without them one client could hold every connection of the listener with
  a byte every few seconds: Bandit's `read_timeout` bounds only the silence
  between two reads, and the routers' own limits run once a request's
  headers are in.

  The listener's name rides in the transport options (`heals_listener:`),
  taken out before the socket is opened.
  """

  alias Healer.HTTP.Watchdog

  @registry Healer.HTTP.ConnectionRegistry
  @defaults %{approvals_api: 32, http_ingest: 128}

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
         :ok <- admit(listener, ip) do
      Watchdog.arm(listener)
      inner.handshake(socket, timeout)
    end
  end

  @doc """
  Counts this process's connection from `ip` toward `listener`'s share for
  that address: `:ok`, or `{:error, :too_many_connections}` past it.
  Register first, then count: connections accepted at once can't all see
  room.
  """
  @spec admit(atom() | nil, :inet.ip_address()) :: :ok | {:error, :too_many_connections}
  def admit(nil, _ip), do: :ok

  def admit(listener, ip) do
    key = {listener, address(ip)}
    {:ok, _} = Registry.register(@registry, key, nil)

    if length(Registry.lookup(@registry, key)) > max(listener) do
      Registry.unregister(@registry, key)
      {:error, :too_many_connections}
    else
      :ok
    end
  end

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
