# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.HTTP do
  @moduledoc """
  A small HTTP listener with no dependencies. It serves two routes:

    * `GET /healthz`: 200 while the reporter process is running, 503 otherwise.
    * `POST /record`: a JSON record, signed with `X-Heals-Signature: sha256=<hex>`
      (HMAC-SHA256 of the body, keyed by `REPORTER_SECRET`). 202 when accepted,
      401 for a missing or bad signature, 413 for a body over 16 KB, 400 for bad
      JSON, 422 for a record that fails the checks.
  """

  @max_body 16 * 1024
  @header_timeout 5_000

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :worker}
  end

  def start_link(%{port: port, secret: secret}) do
    {:ok, listen} =
      :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true, ip: {0, 0, 0, 0}])

    pid = spawn_link(fn -> accept(listen, secret) end)
    {:ok, pid}
  end

  defp accept(listen, secret) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        spawn(fn -> serve(socket, secret) end)
        accept(listen, secret)

      {:error, _} ->
        :ok
    end
  end

  defp serve(socket, secret) do
    try do
      {response, _} = respond(socket, secret)
      :gen_tcp.send(socket, response)
    after
      :gen_tcp.close(socket)
    end
  end

  defp respond(socket, secret) do
    case read_head(socket, "") do
      {:ok, head, rest} ->
        [request_line | header_lines] = String.split(head, "\r\n", trim: true)
        [method, target, _version] = String.split(request_line, " ", parts: 3)
        headers = parse_headers(header_lines)
        route(method, target, headers, rest, socket, secret)

      :error ->
        {reply(400, "bad request"), :closed}
    end
  end

  defp route("GET", "/healthz", _headers, _rest, _socket, _secret) do
    if Process.whereis(Reporter.Service),
      do: {reply(200, "ok"), :ok},
      else: {reply(503, "not ready"), :ok}
  end

  defp route("POST", "/record", headers, rest, socket, secret) do
    length = headers |> Map.get("content-length", "0") |> parse_int()

    cond do
      length == :error -> {reply(400, "bad content-length"), :ok}
      length > @max_body -> {reply(413, "too large"), :ok}
      true ->
        case read_body(socket, rest, length) do
          {:ok, body} -> accept_record(body, Map.get(headers, "x-heals-signature"), secret)
          :error -> {reply(400, "short body"), :ok}
        end
    end
  end

  defp route(_method, _target, _headers, _rest, _socket, _secret), do: {reply(404, "not found"), :ok}

  defp accept_record(body, signature, secret) do
    cond do
      not valid_signature?(secret, body, signature) ->
        {reply(401, "bad signature"), :ok}

      true ->
        with {:ok, decoded} <- decode(body),
             {:ok, record} <- Reporter.Service.record(decoded) do
          :ok = Reporter.Service.emit(record)
          {reply(202, ~s({"accepted":true})), :ok}
        else
          :error -> {reply(400, "bad json"), :ok}
          {:error, reason} -> {reply(422, reason), :ok}
        end
    end
  end

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      _ -> :error
    end
  end

  @doc "Checks an HMAC-SHA256 signature in constant time."
  def valid_signature?(secret, body, "sha256=" <> hex) do
    expected = :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)
    given = String.downcase(hex)
    byte_size(given) == byte_size(expected) and :crypto.hash_equals(expected, given)
  end

  def valid_signature?(_secret, _body, _signature), do: false

  # Reads up to the blank line that ends the headers.
  defp read_head(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        {:ok, head, rest}

      [_partial] ->
        if byte_size(acc) > 8_192 do
          :error
        else
          case :gen_tcp.recv(socket, 0, @header_timeout) do
            {:ok, data} -> read_head(socket, acc <> data)
            {:error, _} -> :error
          end
        end
    end
  end

  defp read_body(_socket, rest, length) when byte_size(rest) >= length,
    do: {:ok, binary_part(rest, 0, length)}

  defp read_body(socket, rest, length) do
    case :gen_tcp.recv(socket, length - byte_size(rest), @header_timeout) do
      {:ok, data} -> {:ok, rest <> data}
      {:error, _} -> :error
    end
  end

  defp parse_headers(lines) do
    for line <- lines, [name, value] <- [String.split(line, ":", parts: 2)], into: %{} do
      {String.downcase(String.trim(name)), String.trim(value)}
    end
  end

  defp parse_int(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> :error
    end
  end

  defp reply(status, text) do
    reason = %{200 => "OK", 202 => "Accepted", 400 => "Bad Request", 401 => "Unauthorized",
               404 => "Not Found", 413 => "Payload Too Large", 422 => "Unprocessable Entity",
               503 => "Service Unavailable"}[status]

    "HTTP/1.1 #{status} #{reason}\r\ncontent-type: text/plain; charset=utf-8\r\n" <>
      "content-length: #{byte_size(text)}\r\nconnection: close\r\n\r\n" <> text
  end
end
