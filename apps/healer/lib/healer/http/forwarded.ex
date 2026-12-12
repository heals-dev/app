defmodule Healer.HTTP.Forwarded do
  @moduledoc """
  Clients behind a trusted proxy (config `trusted_proxies` of
  `:approvals_api` and `:http_ingest`, empty by default): each counts under
  its own address, not the proxy's.

  A request whose connection comes from an address in `trusted_proxies`
  (CIDRs, such as `"127.0.0.2/32"` or `"10.0.0.0/8"`) takes its client's
  address from the forwarding header (`forwarded_header`:
  `"x-forwarded-for"`, the default, or `"forwarded"`): the rightmost
  address in it that is not itself a trusted proxy. Addresses to its left
  were written by the client, so they are never read; if every address is
  a trusted proxy, the leftmost is the client. An entry that is no address
  (`unknown`, an obfuscated name, garbage) ends the walk: the request counts
  under the trusted hop to its right (the peer, when the header is missing
  or its last entry is no address). Only one header is read, the one the
  proxy writes: a client could send the other one through untouched. The
  header of a peer that is no trusted proxy is never read.

  That address becomes the request's `remote_ip`, so every limit keyed on
  the address counts the client: the approvals API's rate buckets and
  failed-token and failed-proof buckets, ingest's failed-token bucket. The
  request also holds a share of the client's connections
  (`Healer.HTTP.Listener.admit/2`: `max_connections_per_address`, and the
  IPv6 prefixes) while it is handled, the same share the client's own
  direct connections count in; past it, `429` before its body is read
  (and `connection: close`, `Healer.HTTP.Close`). So one client behind the
  proxy holding requests open with a slow body holds only its own share,
  and approvers behind the same proxy keep theirs: approve, deny, the kill
  switch.

  The proxy's own connections are counted at accept, before any header,
  so they are not held to one address's share there
  (`Healer.HTTP.Listener`): only to `max_connections_per_proxy` if set, and
  to the listener's `max_connections`. A request still has to be in within
  `request_timeout_ms`, so slow requests through the proxy are bounded as
  before. The proxy must send each request's headers in one piece once it
  has them (every HTTP proxy that writes a forwarding header does): a
  connection whose headers have not come yet can't be told apart.
  """
  @behaviour Plug

  import Plug.Conn

  alias Healer.HTTP.Listener

  @held {__MODULE__, :held}
  @headers ["x-forwarded-for", "forwarded"]

  @impl Plug
  def init(listener), do: listener

  @impl Plug
  def call(conn, listener) do
    proxies = proxies(listener)

    if trusted?(conn.remote_ip, proxies),
      do: count(conn, listener, client(conn, listener, proxies)),
      else: conn
  end

  # The request holds a share of `client`'s connections until it is
  # answered (`release/0`).
  defp count(conn, listener, client) do
    conn = conn |> put_private(:heals_proxy, conn.remote_ip) |> Map.put(:remote_ip, client)

    case Listener.admit(listener, client) do
      :ok ->
        Process.put(@held, {listener, client})
        conn

      {:error, :too_many_connections} ->
        conn
        |> put_resp_header("retry-after", "1")
        |> send_resp(429, "too many requests at once")
        |> halt()
    end
  end

  @doc "Gives back the share the calling connection's request held, if any."
  @spec release() :: :ok
  def release do
    case Process.delete(@held) do
      {listener, client} -> Listener.release(listener, client)
      nil -> :ok
    end
  end

  @doc "Whether `ip` is a trusted proxy of `listener`."
  @spec proxy?(atom() | nil, :inet.ip_address()) :: boolean()
  def proxy?(nil, _ip), do: false
  def proxy?(listener, ip), do: trusted?(ip, proxies(listener))

  @doc """
  The client address of a request from trusted proxy `peer` with
  forwarding header values `values` (each line of it, in order).
  """
  @spec client(:inet.ip_address(), [String.t()], String.t(), [cidr]) :: :inet.ip_address()
        when cidr: {:inet.ip_address(), non_neg_integer()}
  def client(peer, values, header, proxies) do
    values
    |> Enum.join(",")
    |> entries(header)
    |> Enum.reverse()
    |> walk(peer, proxies)
  end

  defp client(conn, listener, proxies),
    do: client(conn.remote_ip, get_req_header(conn, header(listener)), header(listener), proxies)

  defp walk([], last, _proxies), do: last

  defp walk([entry | rest], last, proxies) do
    case parse_address(entry) do
      {:ok, ip} -> if trusted?(ip, proxies), do: walk(rest, ip, proxies), else: ip
      :error -> last
    end
  end

  # The node of each hop: the whole entry for X-Forwarded-For, its `for=`
  # for Forwarded (RFC 7239), unquoted.
  defp entries("", _header), do: []

  defp entries(value, "forwarded") do
    for element <- String.split(value, ","),
        do: element |> String.split(";") |> Enum.find_value("", &for_node/1)
  end

  defp entries(value, _x_forwarded_for),
    do: value |> String.split(",") |> Enum.map(&String.trim/1)

  defp for_node(pair) do
    case String.split(pair, "=", parts: 2) do
      [k, v] -> if String.downcase(String.trim(k)) == "for", do: unquote_node(v)
      _ -> nil
    end
  end

  defp unquote_node(v), do: v |> String.trim() |> String.trim("\"")

  @doc """
  An address from a forwarding header's node: IPv4 or IPv6, either with a
  port (`1.2.3.4:80`, `[::1]:80`), or `:error`.
  """
  @spec parse_address(String.t()) :: {:ok, :inet.ip_address()} | :error
  def parse_address("[" <> rest) do
    with [ip, port] <- String.split(rest, "]", parts: 2),
         true <- port == "" or String.starts_with?(port, ":") do
      parse_ip(ip)
    else
      _ -> :error
    end
  end

  def parse_address(node) do
    case String.split(node, ":") do
      [ipv4, _port] -> parse_ip(ipv4)
      _ -> parse_ip(node)
    end
  end

  defp parse_ip(text) do
    case :inet.parse_strict_address(String.to_charlist(text)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  @doc """
  Checks a listener's `trusted_proxies`, `forwarded_header` and
  `max_connections_per_proxy`: `:ok`, or
  why the healer refuses to start.
  """
  @spec validate(keyword()) :: :ok | {:error, String.t()}
  def validate(cfg) do
    proxies = cfg[:trusted_proxies] || []
    header = cfg[:forwarded_header]
    max = cfg[:max_connections_per_proxy]

    cond do
      not cidrs?(proxies) ->
        {:error, "trusted_proxies must be a list of CIDRs, such as 127.0.0.2/32 or 10.0.0.0/8"}

      header != nil and header not in @headers ->
        {:error, "forwarded_header must be x-forwarded-for or forwarded"}

      not (is_nil(max) or (is_integer(max) and max > 0)) ->
        {:error, "max_connections_per_proxy must be a positive integer"}

      true ->
        :ok
    end
  end

  defp cidrs?(list) when is_list(list), do: Enum.all?(list, &(cidr(&1) != :error))
  defp cidrs?(_), do: false

  @doc "A CIDR (`addr/bits`, or one address) as `{address, bits}`, or `:error`."
  @spec cidr(term()) :: {:ok, {:inet.ip_address(), non_neg_integer()}} | :error
  def cidr(text) when is_binary(text) do
    {addr, bits} =
      case String.split(String.trim(text), "/") do
        [addr] -> {addr, nil}
        [addr, bits] -> {addr, Integer.parse(bits)}
        _ -> {"", nil}
      end

    with {:ok, ip} <- parse_ip(addr),
         ip = unmap(ip),
         max = if(tuple_size(ip) == 4, do: 32, else: 128),
         {n, ""} when n in 0..max//1 <- bits || {max, ""} do
      {:ok, {ip, n}}
    else
      _ -> :error
    end
  end

  def cidr(_), do: :error

  defp proxies(listener) do
    for text <- Application.get_env(:healer, listener, [])[:trusted_proxies] || [],
        {:ok, cidr} <- [cidr(text)],
        do: cidr
  end

  defp header(listener),
    do: Application.get_env(:healer, listener, [])[:forwarded_header] || "x-forwarded-for"

  defp trusted?(ip, proxies) do
    ip = unmap(ip)
    Enum.any?(proxies, fn {net, bits} -> within?(ip, net, bits) end)
  end

  defp within?(ip, net, bits) when tuple_size(ip) == tuple_size(net) do
    size = if tuple_size(ip) == 4, do: 32, else: 128
    shift = size - bits
    Bitwise.bsr(int(ip), shift) == Bitwise.bsr(int(net), shift)
  end

  defp within?(_ip, _net, _bits), do: false

  defp int({_, _, _, _} = ip), do: fold(ip, 8)
  defp int(ip), do: fold(ip, 16)

  defp fold(ip, width),
    do:
      ip
      |> Tuple.to_list()
      |> Enum.reduce(0, fn part, acc -> Bitwise.bor(Bitwise.bsl(acc, width), part) end)

  defp unmap({0, 0, 0, 0, 0, 0xFFFF, ab, cd}),
    do: {Bitwise.bsr(ab, 8), Bitwise.band(ab, 0xFF), Bitwise.bsr(cd, 8), Bitwise.band(cd, 0xFF)}

  defp unmap(ip), do: ip
end
