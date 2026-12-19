# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.ServiceTest do
  use ExUnit.Case, async: false

  alias Reporter.{HTTP, Service}

  @secret "a-long-enough-secret"

  defp env(extra \\ %{}) do
    Map.merge(%{"REPORTER_SECRET" => @secret, "REPORTER_JSONL_PATH" => tmp("entries.jsonl")}, extra)
  end

  defp tmp(name) do
    dir = Path.join(System.tmp_dir!(), "reporter-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Path.join(dir, name)
  end

  describe "settings/1" do
    test "accepts a secret and one sink" do
      assert {:ok, %{port: 8080, sinks: [%{module: Reporter.Sink.JSONL, detail: :none}]}} = Service.settings(env())
    end

    test "refuses a missing or short secret" do
      assert {:error, :missing_secret} = Service.settings(env(%{"REPORTER_SECRET" => ""}))
      assert {:error, :secret_too_short} = Service.settings(env(%{"REPORTER_SECRET" => "short"}))
    end

    test "refuses a bad port" do
      assert {:error, :bad_port} = Service.settings(env(%{"REPORTER_PORT" => "99999"}))
    end

    test "refuses an unknown detail level" do
      assert {:error, {:bad_detail, "JSONL"}} = Service.settings(env(%{"REPORTER_JSONL_DETAIL" => "everything"}))
    end

    test "refuses a config with no sink" do
      assert {:error, :no_sink_configured} = Service.settings(%{"REPORTER_SECRET" => @secret})
    end

    test "sets the webhook sink from its own variables" do
      e = %{"REPORTER_SECRET" => @secret, "REPORTER_WEBHOOK_URL" => "https://example.com/hook",
            "REPORTER_WEBHOOK_SECRET" => "hook-secret-value", "REPORTER_WEBHOOK_DETAIL" => "stack"}
      assert {:ok, %{sinks: [%{module: Reporter.Sink.Webhook, detail: :stack}]}} = Service.settings(e)
    end
  end

  describe "record/1" do
    test "builds a record and strips URLs from text" do
      {:ok, rec} =
        Service.record(%{"kind" => "treatment", "at" => "2026-12-19T10:00:00Z",
                         "remedy" => "rollback to https://internal.example.com/x", "stack" => %{"cluster" => "k3s"}})

      assert rec.kind == :treatment
      refute rec.remedy =~ "internal.example.com"
      assert rec.stack == %{"cluster" => "k3s"}
    end

    test "refuses unknown kinds and bad times" do
      assert {:error, "unknown kind"} = Service.record(%{"kind" => "shell", "at" => "2026-12-19T10:00:00Z"})
      assert {:error, "bad time"} = Service.record(%{"kind" => "treatment", "at" => "yesterday"})
    end
  end

  describe "HTTP.valid_signature?/3" do
    test "accepts the right signature and refuses others" do
      body = ~s({"kind":"treatment"})
      sig = "sha256=" <> (:crypto.mac(:hmac, :sha256, @secret, body) |> Base.encode16(case: :lower))
      assert HTTP.valid_signature?(@secret, body, sig)
      refute HTTP.valid_signature?(@secret, body <> " ", sig)
      refute HTTP.valid_signature?(@secret, body, nil)
      refute HTTP.valid_signature?(@secret, body, "sha256=00")
    end
  end

  describe "over HTTP" do
    setup do
      port = 18_000 + rem(System.unique_integer([:positive]), 1_000)
      path = tmp("live.jsonl")
      {:ok, settings} = Service.settings(env(%{"REPORTER_PORT" => "#{port}", "REPORTER_JSONL_PATH" => path, "REPORTER_JSONL_DETAIL" => "stack"}))
      {:ok, svc} = Service.start_link(settings)
      {:ok, http} = HTTP.start_link(settings)
      on_exit(fn -> Process.exit(svc, :kill); Process.exit(http, :kill) end)
      {:ok, port: port, path: path}
    end

    test "healthz answers 200 while the service runs", %{port: port} do
      assert status(request(port, "GET", "/healthz", "", nil)) == 200
    end

    test "a signed record is accepted and written", %{port: port, path: path} do
      body = ~s({"kind":"treatment","at":"2026-12-19T10:00:00Z","remedy":"rollback"})
      assert status(request(port, "POST", "/record", body, sign(body))) == 202
      Process.sleep(50)
      assert File.read!(path) =~ "rollback"
    end

    test "an unsigned record is refused and nothing is written", %{port: port, path: path} do
      body = ~s({"kind":"treatment","at":"2026-12-19T10:00:00Z","remedy":"forged"})
      assert status(request(port, "POST", "/record", body, nil)) == 401
      Process.sleep(50)
      refute File.exists?(path) and File.read!(path) =~ "forged"
    end

    test "unknown routes are 404", %{port: port} do
      assert status(request(port, "GET", "/nope", "", nil)) == 404
    end
  end

  defp sign(body), do: "sha256=" <> (:crypto.mac(:hmac, :sha256, @secret, body) |> Base.encode16(case: :lower))

  defp status(response), do: response |> String.split(" ", parts: 3) |> Enum.at(1) |> String.to_integer()

  defp request(port, method, path, body, signature) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    sig = if signature, do: "x-heals-signature: #{signature}\r\n", else: ""
    :ok = :gen_tcp.send(sock, "#{method} #{path} HTTP/1.1\r\nhost: x\r\ncontent-length: #{byte_size(body)}\r\n#{sig}\r\n#{body}")
    {:ok, data} = recv_all(sock, "")
    :gen_tcp.close(sock)
    data
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, data} -> recv_all(sock, acc <> data)
      {:error, :closed} -> {:ok, acc}
      {:error, _} -> {:ok, acc}
    end
  end
end
