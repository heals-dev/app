defmodule HealProtocol.TLSTest do
  @moduledoc "Handshakes with the heals profile, ML-DSA-87 certificates on both sides."
  use ExUnit.Case, async: true

  alias HealProtocol.TLS

  defp mldsa_chain do
    spec = fn ->
      {pub, priv} = :public_key.generate_key(:mldsa87)
      [key: {:both, pub, priv}]
    end

    chain = %{root: spec.(), intermediates: [], peer: spec.()}
    :public_key.pkix_test_data(%{server_chain: chain, client_chain: %{chain | peer: spec.()}})
  end

  # The accepted socket is handed to the test process, so it stays open until
  # the test has read the connection (a Task's sockets close when it ends).
  defp handshake(server_opts, client_opts) do
    {:ok, listen} = :ssl.listen(0, [reuseaddr: true] ++ server_opts)
    {:ok, {_, port}} = :ssl.sockname(listen)
    test = self()

    server =
      Task.async(fn ->
        {:ok, socket} = :ssl.transport_accept(listen, 5_000)

        with {:ok, socket} <- :ssl.handshake(socket, 5_000) do
          :ok = :ssl.controlling_process(socket, test)
          {:ok, socket}
        end
      end)

    client = :ssl.connect(~c"localhost", port, client_opts, 5_000)
    server_side = Task.await(server)
    on_exit(fn -> with({:ok, s} <- server_side, do: :ssl.close(s)) end)
    :ssl.close(listen)
    client
  end

  test "mutual TLS with ML-DSA-87 certificates and the hybrid group" do
    %{server_config: server, client_config: client} = mldsa_chain()
    verify = [verify: :verify_peer]
    no_sni = [server_name_indication: :disable]

    {:ok, socket} =
      handshake(
        server ++ verify ++ [fail_if_no_peer_cert: true] ++ TLS.ssl_opts(),
        client ++ verify ++ no_sni ++ TLS.ssl_opts()
      )

    {:ok, info} = :ssl.connection_information(socket, [:protocol, :selected_cipher_suite])
    assert info[:protocol] == :"tlsv1.3"
    assert info[:selected_cipher_suite].cipher == :aes_256_gcm

    {:ok, der} = :ssl.peercert(socket)

    {:OTPCertificate, _, {:SignatureAlgorithm, oid, _}, _} =
      :public_key.pkix_decode_cert(der, :otp)

    # id-ml-dsa-87 (NIST CSOR, FIPS 204)
    assert oid == {2, 16, 840, 1, 101, 3, 4, 3, 19}
    :ssl.close(socket)
  end

  test "a peer that only allows ECDSA can't verify an ML-DSA-87 certificate" do
    %{server_config: server, client_config: client} = mldsa_chain()
    verify = [verify: :verify_peer]
    no_sni = [server_name_indication: :disable]
    ecdsa_only = Keyword.put(TLS.ssl_opts(), :signature_algs, [:ecdsa_secp384r1_sha384])

    assert {:error, _} =
             handshake(
               server ++ verify ++ TLS.ssl_opts(),
               client ++ verify ++ no_sni ++ ecdsa_only
             )
  end

  # A server certificate for `dns` with the given URI SANs.
  defp healer_chain(dns, uris) do
    spec = fn extra ->
      {pub, priv} = :public_key.generate_key(:mldsa87)
      [key: {:both, pub, priv}] ++ extra
    end

    names =
      [dNSName: to_charlist(dns)] ++
        Enum.map(uris, &{:uniformResourceIdentifier, to_charlist(&1)})

    san = {:Extension, {2, 5, 29, 17}, false, names}
    chain = %{root: spec.([]), intermediates: [], peer: spec.(extensions: [san])}
    :public_key.pkix_test_data(%{server_chain: chain, client_chain: %{chain | peer: spec.([])}})
  end

  defp probe_handshake(%{server_config: server, client_config: client}, extra \\ []) do
    verify = [verify: :verify_peer]

    handshake(
      server ++ verify ++ TLS.ssl_opts(),
      client ++
        verify ++
        [server_name_indication: ~c"localhost"] ++
        TLS.probe_ssl_opts() ++
        TLS.verify_healer() ++ extra
    )
  end

  test "a probe connects to a healer whose certificate names it" do
    assert {:ok, socket} = probe_handshake(healer_chain("localhost", [TLS.healer_id()]))
    {:ok, der} = :ssl.peercert(socket)
    assert TLS.healer_id() in TLS.uris(:public_key.pkix_decode_cert(der, :otp))
    :ssl.close(socket)
  end

  test "a certificate from the same CA without the healer identity is refused" do
    for uris <- [[], ["spiffe://heals.dev/patient/checkout"]] do
      assert {:error, {:tls_alert, {:handshake_failure, detail}}} =
               probe_handshake(healer_chain("localhost", uris))

      assert to_string(detail) =~ "not_the_healer"
    end
  end

  test "a healer certificate from another CA is refused, even with the healer identity" do
    healer = healer_chain("localhost", [TLS.healer_id()])
    %{client_config: other} = healer_chain("localhost", [TLS.healer_id()])
    # The probe trusts only the other chain's CA.
    probe = Keyword.put(healer.client_config, :cacerts, other[:cacerts])

    assert {:error, {:tls_alert, {:unknown_ca, _}}} =
             probe_handshake(%{healer | client_config: probe})
  end

  test "the host name is still checked" do
    assert {:error, {:tls_alert, {:bad_certificate, detail}}} =
             probe_handshake(healer_chain("elsewhere.example", [TLS.healer_id()]))

    assert to_string(detail) =~ "hostname_check_failed"
  end

  test "the expected identity can be configured" do
    chain = healer_chain("localhost", ["spiffe://example.org/healer"])
    assert {:error, _} = probe_handshake(chain)

    assert {:ok, socket} =
             probe_handshake(chain, TLS.verify_healer("spiffe://example.org/healer"))

    :ssl.close(socket)
  end

  test "verify_identity passes chain events through and fails bad certificates" do
    id = TLS.healer_id()

    assert {:fail, {:bad_cert, :unknown_ca}} =
             TLS.verify_identity(:cert, {:bad_cert, :unknown_ca}, id)

    assert {:unknown, ^id} = TLS.verify_identity(:cert, {:extension, :any}, id)
    assert {:valid, ^id} = TLS.verify_identity(:cert, :valid, id)
  end
end
