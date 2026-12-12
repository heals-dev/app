defmodule Healer.HTTP.ForwardedTest do
  @moduledoc """
  Clients behind a trusted proxy (`trusted_proxies`): each counts under its
  own address from the forwarding header, for connections and every limit
  keyed on the address, so one client behind the proxy can't hold the
  others' share.
  """
  use Healer.DataCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Healer.Approvals.{Approvers, Router}
  alias Healer.Approvals.Transport, as: ApprovalsTransport
  alias Healer.HTTP.{Forwarded, Listener}
  alias Healer.Ingest.{Throttle, Transport}

  @moduletag :capture_log

  setup do
    Throttle.reset()
    api = Application.get_env(:healer, :approvals_api)
    ingest = Application.get_env(:healer, :http_ingest)
    healing = Application.fetch_env!(:healer, :healing)

    on_exit(fn ->
      Application.put_env(:healer, :approvals_api, api)
      Application.put_env(:healer, :http_ingest, ingest)
      Application.put_env(:healer, :healing, healing)
      Throttle.reset()
    end)

    :ok
  end

  defp set(listener, kv),
    do:
      Application.put_env(
        :healer,
        listener,
        Keyword.merge(Application.get_env(:healer, listener, []), kv)
      )

  defp listen(opts) do
    pid = start_supervised!({Bandit, opts}, id: make_ref())
    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    port
  end

  defp tcp(port), do: :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

  @proxies [{{127, 0, 0, 1}, 32}, {{10, 0, 0, 0}, 8}]

  describe "the client address" do
    test "is the rightmost address that is no trusted proxy" do
      peer = {127, 0, 0, 1}
      client = &Forwarded.client(peer, &1, "x-forwarded-for", @proxies)

      # Addresses the client wrote on the left are never read.
      assert client.(["6.6.6.6, 198.51.100.7"]) == {198, 51, 100, 7}
      assert client.(["6.6.6.6", "198.51.100.7, 10.1.2.3"]) == {198, 51, 100, 7}
      # A client naming a trusted proxy as itself still ends on its own.
      assert client.(["10.9.9.9, 198.51.100.7"]) == {198, 51, 100, 7}
      # Every hop trusted: the leftmost.
      assert client.(["10.0.0.7, 10.0.0.8"]) == {10, 0, 0, 7}
      # No header, or an entry that is no address: the trusted hop to its right.
      assert client.([]) == peer
      assert client.(["198.51.100.7, unknown"]) == peer
      assert client.(["198.51.100.7, garbage, 10.0.0.8"]) == {10, 0, 0, 8}
      # Ports and IPv6.
      assert client.(["198.51.100.7:4711"]) == {198, 51, 100, 7}
      assert client.(["[2001:db8::1]:4711"]) == {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}
      assert client.(["2001:db8::1"]) == {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}
      assert client.(["[2001:db8::1]x"]) == peer
    end

    test "from Forwarded (RFC 7239), when that is the header the proxy writes" do
      client = &Forwarded.client({127, 0, 0, 1}, &1, "forwarded", @proxies)

      assert client.([~s(for=6.6.6.6, for="[2001:db8::1]:4711";proto=https)]) ==
               {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}

      assert client.(["proto=http;For=198.51.100.7;by=10.0.0.1"]) == {198, 51, 100, 7}
      assert client.(["for=198.51.100.7, for=_hidden"]) == {127, 0, 0, 1}
      assert client.(["for=198.51.100.7, proto=http"]) == {127, 0, 0, 1}
    end

    test "trusted proxies are CIDRs; anything else stops the healer" do
      assert Forwarded.cidr("10.0.0.0/8") == {:ok, {{10, 0, 0, 0}, 8}}
      assert Forwarded.cidr("127.0.0.2") == {:ok, {{127, 0, 0, 2}, 32}}
      assert Forwarded.cidr("::1") == {:ok, {{0, 0, 0, 0, 0, 0, 0, 1}, 128}}
      assert Forwarded.cidr("::ffff:10.0.0.1/32") == {:ok, {{10, 0, 0, 1}, 32}}

      for bad <- ["10.0.0.0/33", "10.0.0.0/", "10.0.0.0/8/8", "proxy", "::1/129", 10] do
        assert Forwarded.cidr(bad) == :error
      end

      assert Forwarded.validate(trusted_proxies: ["10.0.0.0/8"], forwarded_header: "forwarded") ==
               :ok

      assert {:error, _} = Forwarded.validate(trusted_proxies: "10.0.0.0/8")
      assert {:error, _} = Forwarded.validate(trusted_proxies: ["10.0.0.0/88"])
      assert {:error, _} = Forwarded.validate(forwarded_header: "x-real-ip")
      assert {:error, _} = Forwarded.validate(max_connections_per_proxy: 0)
      assert Forwarded.validate(max_connections_per_proxy: 64) == :ok

      assert {:error, "trusted_proxies" <> _} =
               ApprovalsTransport.bandit_opts(ip: {127, 0, 0, 1}, port: 0, trusted_proxies: ["x"])

      assert {:error, "trusted_proxies" <> _} =
               Transport.bandit_opts(
                 ip: {127, 0, 0, 1},
                 port: 0,
                 insecure_loopback: true,
                 trusted_proxies: ["x"]
               )
    end

    test "matches IPv4-mapped peers as IPv4, and an IPv6 peer only IPv6 CIDRs" do
      set(:approvals_api, trusted_proxies: ["127.0.0.1/32", "2001:db8::/32"])
      assert Forwarded.proxy?(:approvals_api, {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1})
      assert Forwarded.proxy?(:approvals_api, {0x2001, 0xDB8, 5, 0, 0, 0, 0, 1})
      refute Forwarded.proxy?(:approvals_api, {0x2001, 0xDB9, 0, 0, 0, 0, 0, 1})
      refute Forwarded.proxy?(:approvals_api, {127, 0, 0, 2})
      refute Forwarded.proxy?(nil, {127, 0, 0, 1})
    end
  end

  defp api(remote_ip, forwarded_for, bearer \\ nil) do
    conn = conn(:get, "/v1/whoami") |> Map.put(:remote_ip, remote_ip)

    conn =
      if forwarded_for,
        do: put_req_header(conn, "x-forwarded-for", forwarded_for),
        else: conn

    conn = if bearer, do: put_req_header(conn, "authorization", "Bearer " <> bearer), else: conn
    Router.call(conn, Router.init([]))
  end

  describe "the approvals API" do
    test "keys its address buckets on the forwarded client, only from a trusted proxy" do
      set(:approvals_api,
        rate_limit: [per_address_per_second: 0.001, per_address_burst: 2],
        trusted_proxies: ["127.0.0.1/32"]
      )

      # One client behind the proxy uses up its own bucket...
      assert %{status: 401} = api({127, 0, 0, 1}, "198.51.100.7")
      assert %{status: 401} = api({127, 0, 0, 1}, "198.51.100.7")
      assert %{status: 429} = api({127, 0, 0, 1}, "198.51.100.7")
      # ...and not another's, nor the proxy's own.
      assert %{status: 401} = api({127, 0, 0, 1}, "198.51.100.8")
      assert %{status: 401} = api({127, 0, 0, 1}, nil)

      # A peer that is no trusted proxy: its header is never read.
      assert %{status: 401} = api({192, 0, 2, 1}, "198.51.100.9")
      assert %{status: 401} = api({192, 0, 2, 1}, "198.51.100.10")
      assert %{status: 429} = api({192, 0, 2, 1}, "198.51.100.11")

      # Nothing is held once the requests are answered.
      assert Listener.count(:approvals_api, {198, 51, 100, 7}) == 0
    end

    test "counts failed tokens per forwarded client" do
      set(:approvals_api, trusted_proxies: ["127.0.0.1/32"])

      for _ <- 1..10, do: assert(%{status: 401} = api({127, 0, 0, 1}, "198.51.100.7", "nope"))

      assert %{status: 429, resp_body: "too many failed attempts"} =
               api({127, 0, 0, 1}, "198.51.100.7", "nope")

      assert %{status: 401} = api({127, 0, 0, 1}, "198.51.100.8", "nope")
    end

    test "a request past its client's share is refused before its body is read" do
      set(:approvals_api, trusted_proxies: ["127.0.0.1/32"], max_connections_per_address: 1)

      # Another request of the client is being handled.
      test = self()

      holder =
        spawn(fn ->
          send(test, Listener.admit(:approvals_api, {198, 51, 100, 7}))
          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(holder, :kill) end)
      assert_receive :ok

      conn =
        conn(:post, "/v1/kill-switch", ~s({"on": true}))
        |> put_req_header("x-forwarded-for", "198.51.100.7")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("content-length", "12")
        |> Router.call(Router.init([]))

      assert conn.status == 429
      assert get_resp_header(conn, "connection") == ["close"]
      assert Listener.count(:approvals_api, {198, 51, 100, 7}) == 1
      assert %{status: 401} = api({127, 0, 0, 1}, "198.51.100.8")
    end
  end

  # A request whose body never comes: it holds its connection until the
  # deadline. The webhook callback reads its body before any credential.
  @slow "POST /v1/webhooks/x/callback HTTP/1.1\r\nhost: localhost\r\n" <>
          "content-type: application/json\r\ncontent-length: 100\r\n"

  test "one client behind the proxy holding requests open doesn't lock out approvers" do
    set(:approvals_api, trusted_proxies: ["127.0.0.1/32"], max_connections_per_address: 2)
    {:ok, opts} = ApprovalsTransport.bandit_opts(ip: {127, 0, 0, 1}, port: 0)
    port = listen(opts)

    # The anonymous client holds its share with bodies that never come.
    flood =
      for _ <- 1..2 do
        {:ok, s} = tcp(port)
        :ok = :gen_tcp.send(s, @slow <> "x-forwarded-for: 198.51.100.7\r\n\r\n{")
        s
      end

    eventually(fn -> Listener.count(:approvals_api, {198, 51, 100, 7}) == 2 end)

    # The proxy's connections are not held to one address's share, its
    # next request from the client is refused...
    {:ok, more} = tcp(port)
    :ok = :gen_tcp.send(more, @slow <> "x-forwarded-for: 198.51.100.7\r\n\r\n{")
    assert {:ok, "HTTP/1.1 429" <> _} = :gen_tcp.recv(more, 0, 5_000)

    # ...and an approver behind the same proxy still reaches the kill switch
    # and deny, on connections of their own.
    approver!("boss", ["*=kill_switch", "*=approve"])
    {:ok, token} = Approvers.issue_token("boss", by: "test")

    for {path, body} <- [{"/v1/kill-switch", ~s({"on":true})}, {"/v1/approvals/nope/deny", "{}"}] do
      {:ok, s} = tcp(port)

      :ok =
        :gen_tcp.send(
          s,
          "POST #{path} HTTP/1.1\r\nhost: localhost\r\nx-forwarded-for: 198.51.100.8\r\n" <>
            "authorization: Bearer #{token}\r\ncontent-type: application/json\r\n" <>
            "content-length: #{byte_size(body)}\r\n\r\n" <> body
        )

      assert {:ok, answer} = :gen_tcp.recv(s, 0, 5_000)
      assert answer =~ ~r/\AHTTP\/1.1 (200|404)/
      :gen_tcp.close(s)
    end

    assert Application.fetch_env!(:healer, :healing)[:kill_switch]

    for s <- [more | flood], do: :gen_tcp.close(s)
    eventually(fn -> Listener.count(:approvals_api, {198, 51, 100, 7}) == 0 end)
  end

  test "a proxy's connections are held to max_connections_per_proxy, when set" do
    set(:http_ingest, trusted_proxies: ["127.0.0.1/32"], max_connections_per_proxy: 2)
    {:ok, opts} = Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 0, insecure_loopback: true)
    port = listen(opts)

    {:ok, a} = tcp(port)
    {:ok, b} = tcp(port)
    eventually(fn -> Listener.count_proxy(:http_ingest, {127, 0, 0, 1}) == 2 end)
    assert Listener.count(:http_ingest, {127, 0, 0, 1}) == 0

    {:ok, c} = tcp(port)
    assert :gen_tcp.recv(c, 0, 2_000) == {:error, :closed}
    :gen_tcp.close(a)
    :gen_tcp.close(b)
  end

  test "HTTP ingest counts failed tokens per forwarded client" do
    set(:http_ingest,
      trusted_proxies: ["127.0.0.1/32"],
      token: "s3cret-0123456789abcdef0123456789abcdef"
    )

    ingest = fn client ->
      conn(:post, "/ingest/alertmanager", "{}")
      |> put_req_header("x-forwarded-for", client)
      |> put_req_header("authorization", "Bearer wrong")
      |> Healer.Ingest.Router.call(Healer.Ingest.Router.init([]))
    end

    for _ <- 1..10, do: assert(%{status: 401} = ingest.("198.51.100.7"))
    assert %{status: 429} = ingest.("198.51.100.7")
    assert %{status: 401} = ingest.("198.51.100.8")
    assert Listener.count(:http_ingest, {198, 51, 100, 7}) == 0
  end
end
