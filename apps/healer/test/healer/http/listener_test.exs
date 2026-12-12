defmodule Healer.HTTP.ListenerTest do
  @moduledoc """
  The approvals API and HTTP ingest listeners: connections per remote
  address, checked at accept (also before a TLS handshake); a deadline for a
  request to arrive, however slowly its bytes trickle; and a bound on
  keep-alive requests.
  """
  use Healer.DataCase, async: false

  alias Healer.Approvals.Transport, as: ApprovalsTransport
  alias Healer.HTTP.{Listener, Watchdog}
  alias Healer.Ingest.{Throttle, Transport}
  alias Healer.TestPKI

  @moduletag :capture_log
  @get "GET /healthz HTTP/1.1\r\nhost: localhost\r\n\r\n"

  setup do
    Throttle.reset()
    api = Application.get_env(:healer, :approvals_api)
    ingest = Application.get_env(:healer, :http_ingest)

    on_exit(fn ->
      Application.put_env(:healer, :approvals_api, api)
      Application.put_env(:healer, :http_ingest, ingest)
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

  defp healthz(s) do
    :ok = :gen_tcp.send(s, @get)
    :gen_tcp.recv(s, 0, 2_000)
  end

  test "one address holds at most max_connections_per_address, counted at accept" do
    set(:approvals_api, max_connections_per_address: 2)
    {:ok, opts} = ApprovalsTransport.bandit_opts(ip: {127, 0, 0, 1}, port: 0)
    port = listen(opts)

    # Two silent connections: they have sent nothing, and still count.
    {:ok, a} = tcp(port)
    {:ok, b} = tcp(port)
    eventually(fn -> Listener.count(:approvals_api, {127, 0, 0, 1}) == 2 end)

    {:ok, c} = tcp(port)
    assert :gen_tcp.recv(c, 0, 2_000) == {:error, :closed}

    assert {:ok, "HTTP/1.1 200" <> _} = healthz(a)
    :gen_tcp.close(b)
    eventually(fn -> Listener.count(:approvals_api, {127, 0, 0, 1}) == 1 end)
    {:ok, d} = tcp(port)
    assert {:ok, "HTTP/1.1 200" <> _} = healthz(d)
    :gen_tcp.close(a)
    :gen_tcp.close(d)

    # The other listener keeps a share of its own.
    {:ok, ingest} = Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 0, insecure_loopback: true)
    {:ok, e} = tcp(listen(ingest))
    assert {:ok, "HTTP/1.1 200" <> _} = healthz(e)
  end

  test "with TLS, a connection past the share is closed before its handshake" do
    dir = Path.join(System.tmp_dir!(), "heals-listener-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    pki = TestPKI.ca(dir)
    set(:http_ingest, max_connections_per_address: 1)

    {:ok, opts} =
      Transport.bandit_opts(
        ip: {127, 0, 0, 1},
        port: 0,
        tls: Keyword.take(pki.server, [:certfile, :keyfile]),
        insecure_loopback: true
      )

    port = listen(opts)
    {:ok, held} = tcp(port)
    eventually(fn -> Listener.count(:http_ingest, {127, 0, 0, 1}) == 1 end)

    client = [
      cacertfile: pki.cacertfile,
      verify: :verify_peer,
      server_name_indication: ~c"localhost"
    ]

    assert {:error, _} =
             :ssl.connect(~c"127.0.0.1", port, client ++ HealProtocol.TLS.ssl_opts(), 2_000)

    :gen_tcp.close(held)
    eventually(fn -> Listener.count(:http_ingest, {127, 0, 0, 1}) == 0 end)

    assert {:ok, s} =
             :ssl.connect(
               ~c"127.0.0.1",
               port,
               [:binary, active: false] ++ client ++ HealProtocol.TLS.ssl_opts(),
               2_000
             )

    :ok = :ssl.send(s, @get)
    assert {:ok, "HTTP/1.1 200" <> _} = :ssl.recv(s, 0, 2_000)
    # HTTP/2 is not offered.
    assert :ssl.negotiated_protocol(s) == {:error, :protocol_not_negotiated}
  end

  test "with TLS, new handshakes past the address's or the listener's rate are closed before they start" do
    dir = Path.join(System.tmp_dir!(), "heals-listener-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    pki = TestPKI.ca(dir)

    {:ok, opts} =
      Transport.bandit_opts(
        ip: {127, 0, 0, 1},
        port: 0,
        tls: Keyword.take(pki.server, [:certfile, :keyfile]),
        insecure_loopback: true
      )

    port = listen(opts)

    client =
      [:binary, active: false, cacertfile: pki.cacertfile, verify: :verify_peer] ++
        [server_name_indication: ~c"localhost"] ++ HealProtocol.TLS.ssl_opts()

    connect = fn -> :ssl.connect(~c"127.0.0.1", port, client, 2_000) end

    # The address's bucket: two, then none for a long while.
    set(:http_ingest, handshakes_per_second_per_address: 0.001, handshakes_burst_per_address: 2)
    assert {:ok, a} = connect.()
    assert {:ok, b} = connect.()
    assert {:error, _} = connect.()
    # Those already made are served.
    :ok = :ssl.send(a, @get)
    assert {:ok, "HTTP/1.1 200" <> _} = :ssl.recv(a, 0, 2_000)
    Enum.each([a, b], &:ssl.close/1)

    # The listener's bucket, whatever the address's.
    Throttle.reset()

    set(:http_ingest,
      handshakes_per_second_per_address: 1_000,
      handshakes_burst_per_address: 1_000,
      handshakes_per_second: 0.001,
      handshakes_burst: 1
    )

    assert {:ok, c} = connect.()
    assert {:error, _} = connect.()
    :ssl.close(c)

    # Plain TCP does no handshake and takes no token.
    {:ok, tcp_opts} = Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 0, insecure_loopback: true)
    tcp_port = listen(tcp_opts)

    for _ <- 1..3 do
      {:ok, s} = tcp(tcp_port)
      assert {:ok, "HTTP/1.1 200" <> _} = healthz(s)
      :gen_tcp.close(s)
    end
  end

  test "a request trickling in past request_timeout_ms is cut off" do
    # The trickle below takes about 40 bytes x 5 ms; the deadline leaves room
    # for a loaded machine so the headers are still coming in when it passes.
    set(:http_ingest, request_timeout_ms: 1_000)
    {:ok, opts} = Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 0, insecure_loopback: true)
    port = listen(opts)

    # Headers, one byte at a time, each well within the read timeout.
    {:ok, slow} = tcp(port)

    for <<byte <- "POST /v1/logs HTTP/1.1\r\nhost: loc">> do
      :ok = :gen_tcp.send(slow, <<byte>>)
      Process.sleep(5)
    end

    # A body that never ends.
    {:ok, body} = tcp(port)

    :ok =
      :gen_tcp.send(
        body,
        "POST /v1/logs HTTP/1.1\r\nhost: localhost\r\ncontent-type: application/json\r\n" <>
          "content-length: 100\r\n\r\n{"
      )

    # A connection whose request was in and answered is armed again, and
    # one that is idle past the deadline goes too.
    {:ok, done} = tcp(port)
    assert {:ok, "HTTP/1.1 200" <> _} = healthz(done)

    Process.sleep(1_050)
    # (The watchdog's own sweep may have come first.)
    Watchdog.sweep()

    for s <- [slow, body, done], do: assert(:gen_tcp.recv(s, 0, 1_000) == {:error, :closed})

    # A request in time is answered, and nothing is cut off early.
    {:ok, ok} = tcp(port)
    assert {:ok, "HTTP/1.1 200" <> _} = healthz(ok)
    assert Watchdog.sweep() == 0
    assert {:ok, "HTTP/1.1 200" <> _} = healthz(ok)
  end

  test "a request being handled has no deadline; the next one does" do
    set(:approvals_api, request_timeout_ms: 1)
    me = self()

    pid =
      spawn(fn ->
        Watchdog.arm(:approvals_api)
        send(me, {:at, Watchdog.deadline()})
        Watchdog.disarm()
        send(me, {:disarmed, Watchdog.deadline()})
        Process.sleep(20)
        send(me, {:swept, Watchdog.sweep()})
        Watchdog.rearm()
        Process.sleep(:infinity)
      end)

    assert_receive {:at, at} when is_integer(at)
    assert_receive {:disarmed, nil}
    assert_receive {:swept, 0}
    Process.sleep(10)
    Watchdog.sweep()
    refute Process.alive?(pid)

    # Outside a listener's connection: nothing to arm.
    assert Watchdog.arm(nil) == :ok
    assert Watchdog.rearm() == :ok and Watchdog.disarm() == :ok
  end

  test "keep-alive serves at most max_requests_per_connection requests" do
    {:ok, opts} =
      Transport.bandit_opts(
        ip: {127, 0, 0, 1},
        port: 0,
        insecure_loopback: true,
        max_requests_per_connection: 2
      )

    port = listen(opts)
    {:ok, s} = tcp(port)
    assert {:ok, first} = healthz(s)
    refute first =~ ~r/connection: close/i
    assert {:ok, second} = healthz(s)
    assert second =~ ~r/connection: close/i
    assert :gen_tcp.recv(s, 0, 1_000) == {:error, :closed}

    assert opts[:http_2_options] == [enabled: false]
  end

  # Admits a connection from `ip` in a process of its own, which holds it.
  defp hold(listener, ip) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:admitted, self(), Listener.admit(listener, ip)})
        Process.sleep(:infinity)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)

    receive do
      {:admitted, ^pid, result} -> result
    end
  end

  test "IPv6 /64s also count together by their /56 and /48" do
    set(:approvals_api,
      max_connections_per_address: 2,
      max_connections_per_ipv6_prefix: [{56, 3}, {48, 4}]
    )

    # Four /64s of one /56: the /56 takes three in all.
    assert for(n <- 0..3, do: hold(:approvals_api, {0x2001, 0xDB8, 1, n, 0, 0, 0, 1})) ==
             [:ok, :ok, :ok, {:error, :too_many_connections}]

    assert Listener.count_prefix(:approvals_api, {0x2001, 0xDB8, 1, 9, 0, 0, 0, 1}, 56) == 3

    # Another /56 of the same /48: the /48 takes four in all.
    assert hold(:approvals_api, {0x2001, 0xDB8, 1, 0x100, 0, 0, 0, 1}) == :ok

    assert hold(:approvals_api, {0x2001, 0xDB8, 1, 0x101, 0, 0, 0, 1}) ==
             {:error, :too_many_connections}

    # A refused one holds nothing; another /48, and IPv4, have their own.
    assert Listener.count_prefix(:approvals_api, {0x2001, 0xDB8, 1, 0, 0, 0, 0, 0}, 48) == 4
    assert hold(:approvals_api, {0x2001, 0xDB9, 0, 0, 0, 0, 0, 1}) == :ok
    assert hold(:approvals_api, {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001}) == :ok
  end

  test "the listener's total is well above one address's share, and each IPv6 prefix's" do
    for listener <- [:approvals_api, :http_ingest] do
      cfg = Application.fetch_env!(:healer, listener)
      assert cfg[:max_connections] >= 32 * Listener.max(listener)

      for {bits, max} <- cfg[:max_connections_per_ipv6_prefix] do
        assert bits in [48, 56]
        assert max * 8 <= cfg[:max_connections]
      end
    end
  end

  test "IPv6 addresses count by their /64; mapped IPv4 as IPv4" do
    assert Listener.address({0x2001, 0xDB8, 1, 2, 3, 4, 5, 6}) ==
             {0x2001, 0xDB8, 1, 2, 0, 0, 0, 0}

    assert Listener.address({0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001}) == {10, 0, 0, 1}
    assert Listener.address({10, 0, 0, 1}) == {10, 0, 0, 1}
    assert Listener.admit(nil, {10, 0, 0, 1}) == :ok
  end
end
