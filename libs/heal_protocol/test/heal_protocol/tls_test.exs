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
end
