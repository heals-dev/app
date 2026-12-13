defmodule Healer.Ingest.TransportTest do
  @moduledoc "HTTP ingest over TLS with the heals profile, and the loopback rule."
  use Healer.DataCase, async: false

  alias Healer.Ingest.Transport
  alias Healer.TestPKI

  @moduletag :capture_log
  @port 17_481

  setup do
    dir = Path.join(System.tmp_dir!(), "heals-ingest-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{pki: TestPKI.ca(dir)}
  end

  test "plaintext ingest only on loopback" do
    assert {:ok, opts} =
             Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 1, insecure_loopback: true)

    refute Keyword.has_key?(opts, :scheme)

    assert {:error, "HTTP ingest without TLS may only bind to loopback" <> _} =
             Transport.bandit_opts(ip: {10, 0, 0, 5}, port: 1, insecure_loopback: true)
  end

  test "without a token, ingest needs the explicit loopback opt-in" do
    assert {:error, "HTTP ingest needs a token" <> _} =
             Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 1)
  end

  test "tokens shorter than 32 bytes are refused" do
    assert {:error, "HTTP ingest token is shorter than 32 bytes" <> _} =
             Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 1, token: "short")

    assert {:error, "HTTP ingest token is shorter than 32 bytes" <> _} =
             Transport.bandit_opts(
               ip: {127, 0, 0, 1},
               port: 1,
               tokens: [%{token: String.duplicate("a", 31), patients: :any}]
             )

    assert {:ok, _} =
             Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 1, token: String.duplicate("a", 32))
  end

  test "off loopback, ingest needs a token; an empty token is refused", %{pki: pki} do
    tls = Keyword.take(pki.server, [:certfile, :keyfile])

    assert {:error, "HTTP ingest on 10.0.0.5 needs a token" <> _} =
             Transport.bandit_opts(ip: {10, 0, 0, 5}, port: 1, tls: tls)

    assert {:ok, _} =
             Transport.bandit_opts(
               ip: {10, 0, 0, 5},
               port: 1,
               tls: tls,
               token: "t-0123456789abcdef0123456789abcdef"
             )

    assert {:ok, _} =
             Transport.bandit_opts(
               ip: {10, 0, 0, 5},
               port: 1,
               tls: tls,
               tokens: [%{token: "t-0123456789abcdef0123456789abcdef", patients: ["checkout"]}]
             )

    assert {:error, "HTTP ingest token is empty" <> _} =
             Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 1, token: "")

    assert {:error, "HTTP ingest token is empty" <> _} =
             Transport.bandit_opts(
               ip: {127, 0, 0, 1},
               port: 1,
               tokens: [%{token: "", patients: :any}]
             )

    assert {:error, "HTTP ingest token patients" <> _} =
             Transport.bandit_opts(
               ip: {127, 0, 0, 1},
               port: 1,
               tokens: [%{token: "t-0123456789abcdef0123456789abcdef", patients: []}]
             )

    assert {:error, "http_ingest token entry" <> _} =
             Transport.bandit_opts(
               ip: {127, 0, 0, 1},
               port: 1,
               tokens: [%{token: "t-0123456789abcdef0123456789abcdef"}]
             )
  end

  defp https_get(pki, extra) do
    transport = [cacertfile: pki.cacertfile, verify: :verify_peer] ++ extra

    with {:ok, conn} <-
           Mint.HTTP.connect(:https, "localhost", @port,
             transport_opts: transport,
             protocols: [:http1]
           ),
         {:ok, conn, ref} <- Mint.HTTP.request(conn, "GET", "/healthz", [], nil) do
      status = receive_status(conn, ref)
      Mint.HTTP.close(conn)
      {:ok, status}
    end
  end

  defp receive_status(conn, ref) do
    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          # Not this connection's (another client in the test).
          :unknown ->
            receive_status(conn, ref)

          {:ok, conn, responses} ->
            case Enum.find(responses, &match?({:status, ^ref, _}, &1)) do
              {:status, ^ref, status} -> status
              nil -> receive_status(conn, ref)
            end
        end
    after
      5_000 -> :timeout
    end
  end

  test "with TLS, ingest serves TLS 1.3 with the heals profile only", %{pki: pki} do
    {:ok, opts} =
      Transport.bandit_opts(
        ip: {127, 0, 0, 1},
        port: @port,
        tls: Keyword.take(pki.server, [:certfile, :keyfile]),
        insecure_loopback: true
      )

    start_supervised!({Bandit, opts})

    assert {:ok, 200} = https_get(pki, HealProtocol.TLS.ssl_opts())

    # The failed handshakes write no OTP line of the server's (anyone can
    # fail one, before any authentication).
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      ExUnit.CaptureLog.capture_log([level: :debug], fn ->
        assert {:error, %Mint.TransportError{}} = https_get(pki, versions: [:"tlsv1.2"])

        assert {:error, %Mint.TransportError{}} =
                 https_get(pki, versions: [:"tlsv1.3"], supported_groups: [:x25519])

        Process.sleep(300)
      end)

    refute log =~ "TLS :server", log
  end

  test "the listener holds a bounded number of connections, and drops silent ones" do
    # The defaults: a real bound, divided among the acceptors.
    {:ok, opts} = Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 1, insecure_loopback: true)
    ti = opts[:thousand_island_options]
    assert ti[:num_acceptors] * ti[:num_connections] <= 4_096
    assert ti[:read_timeout] == 15_000

    {:ok, opts} =
      Transport.bandit_opts(
        ip: {127, 0, 0, 1},
        port: @port,
        insecure_loopback: true,
        max_connections: 1,
        read_timeout_ms: 300
      )

    start_supervised!({Bandit, opts})
    tcp = fn -> :gen_tcp.connect(~c"127.0.0.1", @port, [:binary, active: false]) end
    get = "GET /healthz HTTP/1.1\r\nhost: localhost\r\n\r\n"

    # One idle connection takes the only slot: a second gets no answer.
    {:ok, idle} = tcp.()
    Process.sleep(50)
    {:ok, second} = tcp.()
    :ok = :gen_tcp.send(second, get)
    assert {:error, :timeout} = :gen_tcp.recv(second, 0, 200)

    # The silent one is closed after the read timeout, and the waiting one
    # gets the slot.
    assert {:error, :closed} = :gen_tcp.recv(idle, 0, 2_000)
    assert {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(second, 0, 5_000)
  end
end
