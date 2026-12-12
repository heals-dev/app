defmodule Healer.HTTP.CloseTest do
  @moduledoc """
  Answers sent before the body is read close the connection, so Bandit
  doesn't drain an unread body (up to 8 MB) into memory; answers after the
  body is read keep it alive.
  """
  use Healer.DataCase, async: false

  import Plug.Conn

  alias Healer.Approvals.Router, as: ApprovalsRouter
  alias Healer.Approvals.Transport, as: ApprovalsTransport
  alias Healer.Ingest.{Throttle, Transport}

  @moduletag :capture_log

  setup do
    Throttle.reset()
    on_exit(&Throttle.reset/0)
  end

  defp listen(opts) do
    pid = start_supervised!({Bandit, opts}, id: make_ref())
    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    port
  end

  defp ingest do
    {:ok, opts} = Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 0, insecure_loopback: true)
    listen(opts)
  end

  # Sends a request head declaring `length` body bytes, and none of them.
  defp head_only(port, request) do
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    :ok = :gen_tcp.send(s, request)
    {:ok, resp} = :gen_tcp.recv(s, 0, 5_000)
    {s, resp}
  end

  defp closed?(s), do: :gen_tcp.recv(s, 0, 1_000) == {:error, :closed}

  test "a refused ingest request closes at once; its body is never drained" do
    cfg = Application.fetch_env!(:healer, :http_ingest)
    on_exit(fn -> Application.put_env(:healer, :http_ingest, cfg) end)
    port = ingest()

    # 415, 404, /healthz with a body: answered, then closed.
    for {path, ctype} <- [
          {"/v1/logs", "text/plain"},
          {"/nope", "application/json"},
          {"/healthz", "application/json"}
        ] do
      method = if path == "/healthz", do: "GET", else: "POST"

      {s, resp} =
        head_only(
          port,
          "#{method} #{path} HTTP/1.1\r\nhost: localhost\r\ncontent-type: #{ctype}\r\n" <>
            "content-length: 1000000\r\n\r\n"
        )

      assert resp =~ ~r/connection: close/i, path
      assert closed?(s), path
    end

    # 401 for a wrong token.
    Application.put_env(
      :healer,
      :http_ingest,
      Keyword.put(cfg, :token, String.duplicate("t", 32))
    )

    {s, resp} =
      head_only(
        port,
        "POST /v1/logs HTTP/1.1\r\nhost: localhost\r\nauthorization: Bearer nope\r\n" <>
          "content-type: application/json\r\ntransfer-encoding: chunked\r\n\r\n"
      )

    assert resp =~ "401"
    assert closed?(s)
  end

  test "an accepted request keeps its connection alive" do
    port = ingest()
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    body = ~s({"resourceLogs":[]})

    for _ <- 1..2 do
      :ok =
        :gen_tcp.send(
          s,
          "POST /v1/logs HTTP/1.1\r\nhost: localhost\r\ncontent-type: application/json\r\n" <>
            "content-length: #{byte_size(body)}\r\n\r\n" <> body
        )

      {:ok, resp} = :gen_tcp.recv(s, 0, 5_000)
      assert resp =~ "200 OK"
      refute resp =~ ~r/connection: close/i
    end

    :gen_tcp.close(s)
  end

  test "the approvals API closes on a refusal before the body, not after reading it" do
    {:ok, opts} = ApprovalsTransport.bandit_opts(ip: {127, 0, 0, 1}, port: 0)
    port = listen(opts)

    for path <- ["/v1/kill-switch", "/nope"] do
      {s, resp} =
        head_only(
          port,
          "POST #{path} HTTP/1.1\r\nhost: localhost\r\ncontent-length: 1000000\r\n\r\n"
        )

      assert resp =~ ~r/^HTTP\/1.1 40[14]/
      assert closed?(s)
    end

    # Plug-level: a bodiless GET stays alive; a read body is marked.
    conn = ApprovalsRouter.call(conn(:get, "/healthz", nil), ApprovalsRouter.init([]))
    assert get_resp_header(conn, "connection") == []

    conn =
      conn(:post, "/v1/kill-switch", "{}")
      |> put_req_header("content-length", "2")
      |> ApprovalsRouter.call(ApprovalsRouter.init([]))

    assert conn.status == 401
    assert get_resp_header(conn, "connection") == ["close"]
  end

  defp conn(method, path, body), do: Plug.Test.conn(method, path, body)
end
