# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Sink.Webhook do
  @moduledoc """
  Sends each record as a JSON POST to a URL the team chooses: a receiver of
  its own, an automation, or a chat service's incoming webhook that accepts
  JSON. External: the record leaves the install, at the detail level set for
  this sink.

  Options:
    * `url` (required): the address. HTTPS only, unless `allow_http: true`
      (for a receiver on the team's own network).
    * `secret` (optional): when set, each request carries
      `X-Heals-Signature: sha256=<hex>`, an HMAC-SHA256 of the body, so the
      receiver can check where it came from.
    * `timeout` (optional): milliseconds per request. Default 5000.
    * `allow_http` (optional): accept an `http://` address. Default false.

  A failed request is returned as an error. The reporter keeps the sink and
  reports the failure; it never blocks the healer.
  """

  @behaviour Reporter.Sink

  alias Reporter.Record

  @impl true
  def init(%{url: url} = opts) when is_binary(url) do
    uri = URI.parse(url)

    cond do
      uri.scheme == "https" and is_binary(uri.host) ->
        {:ok, settings(url, opts)}

      uri.scheme == "http" and is_binary(uri.host) and Map.get(opts, :allow_http, false) ->
        {:ok, settings(url, opts)}

      true ->
        {:error, :url_must_be_https}
    end
  end

  def init(_opts), do: {:error, :missing_url}

  defp settings(url, opts) do
    %{url: url, secret: Map.get(opts, :secret), signing: signing(opts), timeout: Map.get(opts, :timeout, 5_000)}
  end

  # A key file (`signing_key`) makes the sink sign with the install's enrolment key
  # instead of the shared secret. A key that cannot be read is refused at start.
  defp signing(opts) do
    case Map.get(opts, :signing_key) do
      nil -> nil
      path ->
        case Reporter.Signing.read_key_file(path) do
          {:ok, keys} -> keys
          {:error, _} -> raise ArgumentError, "reporter signing key is unreadable: #{path}"
        end
    end
  end

  @impl true
  def write(%Record{} = record, state) do
    body = record |> Record.to_map() |> JSON.encode!()

    case post(body, state) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The headers for a body, given the sink's settings. Exposed for tests."
  @spec headers(binary(), map()) :: [{String.t(), String.t()}]
  def headers(body, %{signing: %{public_key: _, private_key: _} = keys}) do
    [{"content-type", "application/json"}, {"user-agent", "heals-reporter"} | Reporter.Signing.headers(body, keys)]
  end

  def headers(_body, %{secret: nil}),
    do: [{"content-type", "application/json"}, {"user-agent", "heals-reporter"}]

  def headers(body, %{secret: secret}) do
    signature = :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)

    [
      {"content-type", "application/json"},
      {"user-agent", "heals-reporter"},
      {"x-heals-signature", "sha256=" <> signature}
    ]
  end

  defp post(body, %{url: url, timeout: timeout} = state) do
    headers = headers(body, state)

    request_headers =
      Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    request = {String.to_charlist(url), request_headers, ~c"application/json", body}
    options = [{:timeout, timeout}, {:connect_timeout, timeout}, {:ssl, ssl}]

    case :httpc.request(:post, request, options, body_format: :binary) do
      {:ok, {{_version, status, _reason}, _headers, _body}} when status in 200..299 -> :ok
      {:ok, {{_version, status, _reason}, _headers, _body}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end
end
