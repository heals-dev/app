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
    assert {:ok, opts} = Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 1)
    refute Keyword.has_key?(opts, :scheme)

    assert {:error, "HTTP ingest without TLS may only bind to loopback" <> _} =
             Transport.bandit_opts(ip: {10, 0, 0, 5}, port: 1)
  end

  test "off loopback, ingest needs a token; an empty token is refused", %{pki: pki} do
    tls = Keyword.take(pki.server, [:certfile, :keyfile])

    assert {:error, "HTTP ingest on 10.0.0.5 needs a token" <> _} =
             Transport.bandit_opts(ip: {10, 0, 0, 5}, port: 1, tls: tls)

    assert {:ok, _} = Transport.bandit_opts(ip: {10, 0, 0, 5}, port: 1, tls: tls, token: "t")

    assert {:ok, _} =
             Transport.bandit_opts(
               ip: {10, 0, 0, 5},
               port: 1,
               tls: tls,
               tokens: [%{token: "t", patients: ["checkout"]}]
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
               tokens: [%{token: "t", patients: []}]
             )

    assert {:error, "http_ingest token entry" <> _} =
             Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 1, tokens: [%{token: "t"}])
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
        {:ok, conn, responses} = Mint.HTTP.stream(conn, message)

        case Enum.find(responses, &match?({:status, ^ref, _}, &1)) do
          {:status, ^ref, status} -> status
          nil -> receive_status(conn, ref)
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
        tls: Keyword.take(pki.server, [:certfile, :keyfile])
      )

    start_supervised!({Bandit, opts})

    assert {:ok, 200} = https_get(pki, HealProtocol.TLS.ssl_opts())
    assert {:error, %Mint.TransportError{}} = https_get(pki, versions: [:"tlsv1.2"])

    assert {:error, %Mint.TransportError{}} =
             https_get(pki, versions: [:"tlsv1.3"], supported_groups: [:x25519])
  end
end
