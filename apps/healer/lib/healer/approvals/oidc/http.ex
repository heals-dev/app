defmodule Healer.Approvals.OIDC.HTTP do
  @moduledoc """
  How the healer reads an issuer's discovery document and JWKS: one `GET`
  with Mint, nothing followed.

    * `https` is verified: TLS 1.3, the issuer's certificate checked against
      a pinned CA file (`ca_file`) or else the system's CAs, and the host
      name;
    * plain `http` only to a loopback host (a local test IdP);
    * no redirects, at most `max_body` bytes (64 KiB), within `timeout_ms`
      overall; only a `200` with a JSON object counts.
  """

  @type opts :: [ca_file: String.t() | nil, timeout_ms: pos_integer(), max_body: pos_integer()]

  @doc "Fetches a JSON object: `{:ok, map}` or `{:error, reason}`."
  @spec get_json(String.t(), opts()) :: {:ok, map()} | {:error, term()}
  def get_json(url, opts) do
    timeout = opts[:timeout_ms] || 5_000
    max = opts[:max_body] || 65_536

    with {:ok, uri} <- allowed(url),
         {:ok, conn} <-
           Mint.HTTP.connect(String.to_existing_atom(uri.scheme), uri.host, uri.port,
             mode: :passive,
             protocols: [:http1],
             transport_opts: transport_opts(uri.scheme, opts[:ca_file]) ++ [timeout: timeout]
           ),
         {:ok, conn, ref} <-
           Mint.HTTP.request(conn, "GET", path(uri), [{"accept", "application/json"}], nil),
         {:ok, 200, body} <- await(conn, ref, timeout, max),
         {:ok, %{} = map} <- Jason.decode(body) do
      {:ok, map}
    else
      {:ok, status, _body} when is_integer(status) -> {:error, {:status, status}}
      {:ok, _not_an_object} -> {:error, :not_an_object}
      {:error, %Jason.DecodeError{}} -> {:error, :not_json}
      {:error, _conn, reason} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Whether a URL may be fetched: `https`, or `http` to a loopback host."
  @spec allowed(term()) :: {:ok, URI.t()} | {:error, :insecure_url}
  def allowed(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} = uri when is_binary(h) and h != "" -> {:ok, uri}
      %URI{scheme: "http", host: h} = uri when is_binary(h) -> loopback(uri)
      _ -> {:error, :insecure_url}
    end
  end

  def allowed(_url), do: {:error, :insecure_url}

  defp loopback(uri), do: if(loopback?(uri.host), do: {:ok, uri}, else: {:error, :insecure_url})

  @doc "Whether a host name or address is this machine."
  @spec loopback?(String.t()) :: boolean()
  def loopback?("localhost"), do: true

  def loopback?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  defp path(uri), do: (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

  defp transport_opts("https", ca) do
    cas = if ca, do: [cacertfile: ca], else: [cacerts: :public_key.cacerts_get()]
    [verify: :verify_peer, versions: [:"tlsv1.3"]] ++ cas
  end

  defp transport_opts(_scheme, _ca), do: []

  defp await(conn, ref, timeout, max) do
    deadline = System.monotonic_time(:millisecond) + timeout
    result = recv(conn, ref, %{status: nil, body: [], size: 0}, deadline, max)
    Mint.HTTP.close(conn)
    result
  end

  defp recv(conn, ref, acc, deadline, max) do
    left = deadline - System.monotonic_time(:millisecond)

    with true <- left > 0 || {:error, :timeout},
         {:ok, conn, responses} <- Mint.HTTP.recv(conn, 0, left) do
      acc = Enum.reduce(responses, acc, &collect(&1, ref, &2))

      cond do
        acc.size > max -> {:error, :too_large}
        acc[:done] -> {:ok, acc.status, IO.iodata_to_binary(acc.body)}
        true -> recv(conn, ref, acc, deadline, max)
      end
    else
      {:error, _conn, reason, _responses} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp collect({:status, ref, status}, ref, acc), do: %{acc | status: status}

  defp collect({:data, ref, data}, ref, acc),
    do: %{acc | body: [acc.body, data], size: acc.size + byte_size(data)}

  defp collect({:done, ref}, ref, acc), do: Map.put(acc, :done, true)
  defp collect(_other, _ref, acc), do: acc
end
