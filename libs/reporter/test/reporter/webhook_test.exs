# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.WebhookTest do
  use ExUnit.Case, async: true
  alias Reporter.{Record, Sink}

  defp record do
    %Record{
      kind: :heal,
      at: ~U[2026-12-19 10:00:00Z],
      signal: "crash loop",
      verdict: "verified",
      stack: %{"kubernetes" => "1.37"}
    }
  end

  test "refuses a plain http address unless allowed" do
    assert {:error, :url_must_be_https} =
             Sink.Webhook.init(%{url: "http://receiver.example/hook"})

    assert {:ok, _} = Sink.Webhook.init(%{url: "http://receiver.example/hook", allow_http: true})
    assert {:ok, _} = Sink.Webhook.init(%{url: "https://receiver.example/hook"})
    assert {:error, :missing_url} = Sink.Webhook.init(%{})
  end

  test "a secret adds an HMAC-SHA256 signature of the body" do
    body = ~s({"kind":"heal"})
    headers = Sink.Webhook.headers(body, %{secret: "s3cret"})
    expected = :crypto.mac(:hmac, :sha256, "s3cret", body) |> Base.encode16(case: :lower)
    assert {"x-heals-signature", "sha256=" <> expected} in headers
  end

  test "no secret, no signature header" do
    headers = Sink.Webhook.headers("{}", %{secret: nil})
    refute Enum.any?(headers, fn {k, _} -> k == "x-heals-signature" end)
  end

  test "posts the record as JSON and accepts a 2xx answer" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    parent = self()

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listen, 5_000)
        {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)
        send(parent, {:request, request})

        :ok =
          :gen_tcp.send(
            socket,
            "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
          )

        :gen_tcp.close(socket)
      end)

    # Plain HTTP for the test receiver only; production needs https.
    {:ok, state} =
      Sink.Webhook.init(%{url: "http://127.0.0.1:#{port}/hook", allow_http: true, secret: "k"})

    assert {:ok, _} = Sink.Webhook.write(record(), state)

    assert_receive {:request, request}, 5_000
    assert request =~ "POST /hook HTTP/1.1"
    assert request =~ ~s("kind":"heal")
    assert request =~ "x-heals-signature: sha256="
    Task.await(server)
    :gen_tcp.close(listen)
  end

  test "a non-2xx answer is an error, not a crash" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listen, 5_000)
        {:ok, _} = :gen_tcp.recv(socket, 0, 5_000)

        :ok =
          :gen_tcp.send(
            socket,
            "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
          )

        :gen_tcp.close(socket)
      end)

    {:ok, state} = Sink.Webhook.init(%{url: "http://127.0.0.1:#{port}/hook", allow_http: true})
    assert {:error, {:http_status, 500}} = Sink.Webhook.write(record(), state)
    Task.await(server)
    :gen_tcp.close(listen)
  end
end
