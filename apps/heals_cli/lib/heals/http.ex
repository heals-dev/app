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

  An address given as an IP is checked against the certificate's IP names
  (SNI can't carry it, and OTP skips its own name check without SNI), never
  left unchecked.

  An answer is read as it streams and cut off past #{4_000_000} bytes.

  Plain HTTP only to a loopback address. No redirects are followed.
  """

  @max_body 4_000_000
  @timeout 15_000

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

      http_opts = [ssl: ssl, timeout: @timeout, connect_timeout: 5_000, autoredirect: false]

      opts_ = [
        body_format: :binary,
        sync: false,
        stream: {:self, :once},
        max_body_size: @max_body
      ]

      case :httpc.request(method, req, http_opts, opts_) do
        {:ok, ref} -> receive_answer(ref, opts)
        {:error, reason} -> unreachable(reason, opts)
      end
    end
  end

  # The answer, read as it comes: a 2xx answer is streamed and cut off past
  # @max_body (or refused at once if its content-length says so), so it is
  # never held whole first. httpc streams only 200 and 206; any other answer
  # httpc collects itself, in its own process: its max_body_size refuses one
  # whose length or chunks pass @max_body, and one with neither (ended by
  # closing the connection) is watched by the memory it takes here, and
  # cancelled past @max_growth (the CLI runs nothing else).
  @max_growth 8 * @max_body
  @watch_ms 100

  defp receive_answer(ref, opts) do
    deadline = System.monotonic_time(:millisecond) + @timeout
    wait(ref, opts, deadline, :erlang.memory(:total))
  end

  defp wait(ref, opts, deadline, baseline) do
    receive do
      {:http, {^ref, :stream_start, headers, pid}} ->
        if too_long?(headers),
          do: cancel(ref),
          else: stream(ref, pid, [], 0, deadline)

      {:http, {^ref, {{_, status, _}, _headers, resp}}} when byte_size(resp) <= @max_body ->
        {:ok, status, resp}

      {:http, {^ref, {{_, _status, _}, _headers, _resp}}} ->
        {:error, "the answer is too large"}

      # httpc's max_body_size: past it by content-length, or by chunks.
      {:http, {^ref, {:error, :body_too_big}}} ->
        {:error, "the answer is too large"}

      {:http, {^ref, {:error, {:body_too_long, _}}}} ->
        {:error, "the answer is too large"}

      {:http, {^ref, {:error, reason}}} ->
        unreachable(reason, opts)
    after
      min(@watch_ms, max(deadline - System.monotonic_time(:millisecond), 0)) ->
        cond do
          System.monotonic_time(:millisecond) >= deadline ->
            cancel(ref, unreachable(:timeout, opts))

          :erlang.memory(:total) - baseline > @max_growth ->
            cancel(ref)

          true ->
            wait(ref, opts, deadline, baseline)
        end
    end
  end

  defp stream(ref, pid, acc, size, deadline) do
    :ok = :httpc.stream_next(pid)

    receive do
      {:http, {^ref, :stream, part}} when size + byte_size(part) <= @max_body ->
        stream(ref, pid, [acc | part], size + byte_size(part), deadline)

      {:http, {^ref, :stream, _part}} ->
        cancel(ref)

      {:http, {^ref, :stream_end, _headers}} ->
        {:ok, 200, IO.iodata_to_binary(acc)}

      {:http, {^ref, {:error, reason}}} ->
        {:error, "the answer was cut off: #{inspect(reason)}"}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        cancel(ref, {:error, "the answer took too long"})
    end
  end

  defp too_long?(headers) do
    case List.keyfind(headers, ~c"content-length", 0) do
      {_, n} -> match?({len, ""} when len > @max_body, Integer.parse(to_string(n)))
      nil -> false
    end
  end

  defp cancel(ref, result \\ {:error, "the answer is too large"}) do
    :httpc.cancel_request(ref)
    result
  end

  defp unreachable(reason, opts),
    do:
      {:error,
       "could not reach #{if opts[:idp], do: "the provider", else: "the healer"}: #{inspect(reason)}"}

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
            {:error, "CA file not found: #{ca}" <> Heals.Init.moved_hint()}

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
    [verify: :verify_peer, versions: [:"tlsv1.3"]] ++ name_check(host) ++ cas
  end

  defp tls(ca, host) do
    [
      verify: :verify_peer,
      cacertfile: to_charlist(ca),
      versions: [:"tlsv1.3"],
      ciphers: [%{key_exchange: :any, cipher: :aes_256_gcm, mac: :aead, prf: :sha384}],
      supported_groups: [:secp384r1mlkem1024, :mlkem1024]
    ] ++ name_check(host)
  end

  # A host name is sent as SNI and checked by OTP against the certificate's
  # DNS names. SNI can't carry an IP address, and turning it off turns OTP's
  # name check off too, so for an IP the peer certificate is checked here
  # against its IP names (verify_fun), never skipped.
  defp name_check(host) do
    case :inet.parse_address(to_charlist(host)) do
      {:ok, ip} ->
        [server_name_indication: :disable, verify_fun: {&verify_ip/3, ip}]

      _ ->
        [
          server_name_indication: to_charlist(host),
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]
    end
  end

  @doc false
  # OTP's default checks (a bad certificate fails, unknown extensions are
  # left to it), and for the peer's own certificate, its IP names.
  def verify_ip(_cert, {:bad_cert, _} = reason, _ip), do: {:fail, reason}
  def verify_ip(_cert, {:extension, _}, ip), do: {:unknown, ip}
  def verify_ip(_cert, :valid, ip), do: {:valid, ip}

  def verify_ip(cert, :valid_peer, ip) do
    if :public_key.pkix_verify_hostname(cert, ip: ip),
      do: {:valid, ip},
      else: {:fail, {:bad_cert, :hostname_check_failed}}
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
