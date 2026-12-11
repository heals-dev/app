defmodule Heals.HTTP do
  @moduledoc """
  The CLI's HTTP client: OTP's `:httpc`, nothing else.

  To the healer, HTTPS is always verified against a pinned CA file
  (`HEALS_CA`), never the system's store: TLS 1.3 only, AES-256-GCM, the
  ML-KEM-1024 key exchanges the healer offers (P-384 + ML-KEM-1024 hybrid,
  then ML-KEM-1024), and the host name checked against the certificate.

  To an OpenID provider (`idp: true`, for `heals login`): TLS 1.3 with OTP's
  default ciphers and groups (hybrid ML-KEM first), verified against the
  provider's CA file if given (`HEALS_OIDC_CA`), else the system's CAs, and
  the host name checked.

  Plain HTTP only to a loopback address. No redirects are followed.
  """

  @max_body 4_000_000

  @type response :: {:ok, non_neg_integer(), binary()} | {:error, String.t()}

  @doc "Sends one request; `body` is iodata or nil."
  @spec request(atom(), String.t(), [{String.t(), String.t()}], iodata() | nil, keyword()) ::
          response()
  def request(method, url, headers, body, opts) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    ssl = if opts[:idp], do: idp_ssl_opts(url, opts[:ca]), else: ssl_opts(url, opts[:ca])

    with {:ok, ssl} <- ssl do
      headers = Enum.map(headers, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)
      type = to_charlist(opts[:content_type] || "application/json")

      req =
        if body,
          do: {to_charlist(url), headers, type, IO.iodata_to_binary(body)},
          else: {to_charlist(url), headers}

      http_opts = [ssl: ssl, timeout: 15_000, connect_timeout: 5_000, autoredirect: false]

      case :httpc.request(method, req, http_opts, body_format: :binary) do
        {:ok, {{_, status, _}, _headers, resp}} when byte_size(resp) <= @max_body ->
          {:ok, status, resp}

        {:ok, _} ->
          {:error, "the answer is too large"}

        {:error, reason} ->
          {:error,
           "could not reach #{if opts[:idp], do: "the provider", else: "the healer"}: #{inspect(reason)}"}
      end
    end
  end

  @doc """
  TLS options for a URL: for `https`, verified against the CA file; for
  `http`, none, and only to a loopback host.
  """
  @spec ssl_opts(String.t(), String.t() | nil) :: {:ok, keyword()} | {:error, String.t()}
  def ssl_opts(url, ca) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        cond do
          ca in [nil, ""] ->
            {:error, "https needs the healer's CA file: set HEALS_CA or --ca"}

          not File.regular?(ca) ->
            {:error, "CA file not found: #{ca}"}

          true ->
            {:ok, tls(ca, host)}
        end

      %URI{scheme: "http", host: host} when is_binary(host) ->
        if loopback?(host),
          do: {:ok, []},
          else: {:error, "plain http only to a loopback address; use https"}

      _ ->
        {:error, "the healer URL must be https://host:port (or http:// to loopback)"}
    end
  end

  @doc """
  TLS options for an OpenID provider's URL: for `https`, verified against
  the CA file if given, else the system's CAs; for `http`, none, and only to
  a loopback host.
  """
  @spec idp_ssl_opts(String.t(), String.t() | nil) :: {:ok, keyword()} | {:error, String.t()}
  def idp_ssl_opts(url, ca) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        cond do
          ca in [nil, ""] -> {:ok, idp_tls([cacerts: :public_key.cacerts_get()], host)}
          File.regular?(ca) -> {:ok, idp_tls([cacertfile: to_charlist(ca)], host)}
          true -> {:error, "CA file not found: #{ca}"}
        end

      %URI{scheme: "http", host: host} when is_binary(host) ->
        if loopback?(host),
          do: {:ok, []},
          else: {:error, "plain http only to a loopback address; the provider needs https"}

      _ ->
        {:error, "the provider URL must be https://host[:port]/..."}
    end
  end

  defp idp_tls(cas, host) do
    [
      verify: :verify_peer,
      versions: [:"tlsv1.3"],
      server_name_indication: sni(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ] ++ cas
  end

  defp tls(ca, host) do
    [
      verify: :verify_peer,
      cacertfile: to_charlist(ca),
      versions: [:"tlsv1.3"],
      ciphers: [%{key_exchange: :any, cipher: :aes_256_gcm, mac: :aead, prf: :sha384}],
      supported_groups: [:secp384r1mlkem1024, :mlkem1024],
      server_name_indication: sni(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  # An IP address is checked against the certificate's IP names; SNI carries
  # only host names.
  defp sni(host) do
    case :inet.parse_address(to_charlist(host)) do
      {:ok, _ip} -> :disable
      _ -> to_charlist(host)
    end
  end

  @doc "Whether a host is this machine."
  @spec loopback?(String.t()) :: boolean()
  def loopback?(host) when host in ["localhost", "::1", "[::1]"], do: true

  def loopback?(host) do
    case :inet.parse_address(to_charlist(String.trim(host, "[") |> String.trim("]"))) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end
end
