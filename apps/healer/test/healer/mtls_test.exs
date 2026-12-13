defmodule Healer.MTLSTest do
  @moduledoc "Probe identity from client certificates, end to end over TLS."
  use Healer.DataCase, async: false

  alias Healer.Ingest.Throttle
  alias Healer.ProbeLink.{Connections, Identity, TLS, Transport}
  alias Healer.TestPKI
  alias X509.Certificate.Validity

  @moduletag :capture_log
  @port 17_447

  setup do
    dir = Path.join(System.tmp_dir!(), "heals-pki-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{pki: TestPKI.ca(dir)}
  end

  defp with_probe_link(changes) do
    cfg = Application.fetch_env!(:healer, :probe_link)
    Application.put_env(:healer, :probe_link, Keyword.merge(cfg, changes))
    on_exit(fn -> Application.put_env(:healer, :probe_link, cfg) end)
  end

  defp start_tls_healer(pki) do
    tls = Keyword.take(pki.server, [:certfile, :keyfile, :cacertfile])
    {:ok, adapter_opts} = TLS.adapter_opts(ip: {127, 0, 0, 1}, tls: tls)
    # As the healer starts it: its transport and Ranch options included.
    start_supervised!(Healer.Application.probe_link_server(@port, adapter_opts))
  end

  # A process whose handshake from `ip` is under way (Transport.admit/1),
  # once it is counted.
  defp handshaking(ip) do
    me = self()

    pid =
      spawn(fn ->
        Transport.admit(ip)
        send(me, {:admitted, self()})
        Process.sleep(:infinity)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:admitted, ^pid}, 2_000
    pid
  end

  defp start_probe(patient, client) do
    start_supervised!(
      {HealProbe,
       patient: patient,
       healer: "localhost:#{@port}",
       tls: Keyword.take(client, [:certfile, :keyfile, :cacertfile]),
       flush_ms: 20}
    )
  end

  # A gRPC channel to the healer with `client`'s certificate.
  defp channel(client) do
    ssl =
      [
        certfile: client[:certfile],
        keyfile: client[:keyfile],
        cacertfile: client[:cacertfile],
        verify: :verify_peer
      ] ++
        HealProtocol.TLS.probe_ssl_opts() ++
        HealProtocol.TLS.verify_healer(HealProtocol.TLS.healer_id())

    {:ok, channel} =
      GRPC.Stub.connect("localhost:#{@port}",
        adapter: GRPC.Client.Adapters.Mint,
        cred: GRPC.Credential.new(ssl: ssl)
      )

    channel
  end

  # :ssl options for a raw client connection with `client`'s certificate.
  defp raw_ssl(client) do
    [
      certfile: client[:certfile],
      keyfile: client[:keyfile],
      cacertfile: client[:cacertfile],
      verify: :verify_peer,
      active: false
    ] ++
      HealProtocol.TLS.probe_ssl_opts() ++
      HealProtocol.TLS.verify_healer(HealProtocol.TLS.healer_id())
  end

  # A raw TCP read past any TLS alert the healer sends as it closes.
  defp tcp_recv(sock, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, <<21, _::binary>>} -> tcp_recv(sock, timeout)
      other -> other
    end
  end

  defp connected?(patient), do: Registry.lookup(Healer.SessionRegistry, patient) != []

  describe "identity from a certificate" do
    test "patient and multi-patient probe identities", %{pki: pki} do
      assert {:patient, "checkout"} =
               Identity.from_der(
                 TestPKI.client(pki, "a", "spiffe://heals.dev/patient/checkout")[:der]
               )

      assert {:probe, "k8s"} =
               Identity.from_der(TestPKI.client(pki, "b", "spiffe://heals.dev/probe/k8s")[:der])
    end

    test "another trust domain, other URIs, no SAN or junk are unknown", %{pki: pki} do
      assert :unknown =
               Identity.from_der(
                 TestPKI.client(pki, "c", "spiffe://evil.example/patient/checkout")[:der]
               )

      assert :unknown =
               Identity.from_der(TestPKI.client(pki, "d", "spiffe://heals.dev/admin/root")[:der])

      assert :unknown = Identity.from_der(TestPKI.client(pki, "e", nil)[:der])
      assert :unknown = Identity.from_der("not a certificate")
    end

    test "a certificate on the deny list is denied, by URI or by serial", %{pki: pki} do
      der = TestPKI.client(pki, "revoked", "spiffe://heals.dev/patient/checkout")[:der]
      assert {:patient, "checkout"} = Identity.from_der(der)

      with_probe_link(deny_ids: ["spiffe://heals.dev/patient/checkout"])
      assert :denied = Identity.from_der(der)
      refute Identity.allows?(:denied, "checkout")

      serial =
        der
        |> :public_key.pkix_decode_cert(:plain)
        |> elem(1)
        |> elem(2)

      with_probe_link(deny_ids: [], deny_serials: [serial])
      assert :denied = Identity.from_der(der)

      other = TestPKI.client(pki, "fine", "spiffe://heals.dev/patient/checkout")[:der]
      assert {:patient, "checkout"} = Identity.from_der(other)
    end

    test "a certificate past its notAfter is expired and may report for no one", %{pki: pki} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      gone = Validity.new(DateTime.add(now, -7200), DateTime.add(now, -60))
      uri = "spiffe://heals.dev/patient/checkout"

      der = TestPKI.client(pki, "old", uri, validity: gone)[:der]
      assert :expired = Identity.from_der(der)
      refute Identity.allows?(:expired, "checkout")
      assert Identity.not_after(der) == DateTime.add(now, -60)

      later = Validity.new(DateTime.add(now, -60), DateTime.add(now, 86_400))
      der = TestPKI.client(pki, "new", uri, validity: later)[:der]
      assert {:patient, "checkout"} = Identity.from_der(der)
      assert Identity.not_after(der) == DateTime.add(now, 86_400)
      assert Identity.not_after("junk") == nil

      # From 2050 a notAfter is a GeneralizedTime; from 1950 to 2049 a UTCTime.
      far = ~U[2051-02-03 04:05:06Z]
      der = TestPKI.client(pki, "far", uri, validity: Validity.new(now, far))[:der]
      assert Identity.not_after(der) == far
      assert {:patient, "checkout"} = Identity.from_der(der)

      old = Validity.new(~U[1990-01-01 00:00:00Z], ~U[1999-12-31 23:59:59Z])
      der = TestPKI.client(pki, "1999", uri, validity: old)[:der]
      assert Identity.not_after(der) == ~U[1999-12-31 23:59:59Z]
      assert :expired = Identity.from_der(der)
    end

    test "the deny lists from the environment: spaces ignored, bad entries refused",
         %{pki: pki} do
      der = TestPKI.client(pki, "spaced", "spiffe://heals.dev/patient/b")[:der]
      ids = "spiffe://heals.dev/patient/a, spiffe://heals.dev/patient/b ,,"

      assert Identity.deny_ids(ids) == [
               "spiffe://heals.dev/patient/a",
               "spiffe://heals.dev/patient/b"
             ]

      with_probe_link(deny_ids: Identity.deny_ids(ids))
      assert :denied = Identity.from_der(der)

      assert Identity.deny_serials(" 0a, FF ,") == [10, 255]

      for bad <- ["heals.dev/patient/a", "spiffe://", "spiffe://heals.dev", "https://x/y"] do
        assert_raise ArgumentError, ~r/HEALS_DENY_IDS/, fn -> Identity.deny_ids(bad) end
      end

      for bad <- ["0x1f", "zz", "-1", "1 2"] do
        assert_raise ArgumentError, ~r/HEALS_DENY_SERIALS/, fn -> Identity.deny_serials(bad) end
      end

      # runtime.exs reads them this way.
      System.put_env("HEALS_DENY_IDS", ids)
      System.put_env("HEALS_DENY_SERIALS", " 0a, FF")

      try do
        link = Config.Reader.read!("config/runtime.exs", env: :test)[:healer][:probe_link]
        assert link[:deny_ids] == Identity.deny_ids(ids)
        assert link[:deny_serials] == [10, 255]

        System.put_env("HEALS_DENY_IDS", "spiffe://heals.dev/patient/a, not-a-uri")

        assert_raise ArgumentError, fn ->
          Config.Reader.read!("config/runtime.exs", env: :test)
        end
      after
        System.delete_env("HEALS_DENY_IDS")
        System.delete_env("HEALS_DENY_SERIALS")
      end
    end

    test "what each identity may report for" do
      with_probe_link(multi_patient_probes: %{"k8s" => :any, "edge" => ["a", "b"]})

      assert Identity.allows?(:none, "anything")
      assert Identity.allows?({:patient, "a"}, "a")
      refute Identity.allows?({:patient, "a"}, "b")
      assert Identity.allows?({:probe, "k8s"}, "whatever")
      assert Identity.allows?({:probe, "edge"}, "b")
      refute Identity.allows?({:probe, "edge"}, "c")
      refute Identity.allows?({:probe, "unlisted"}, "a")
      refute Identity.allows?(:unknown, "a")
    end

    test "a plain stream has no identity" do
      assert :none = Identity.of_stream(nil)
    end

    test "under TLS, a stream without a certificate may report for no one" do
      no_cert = %{adapter: __MODULE__.NoCert, payload: nil}
      assert :unknown = Identity.of_stream(no_cert, true)
      assert :unknown = Identity.of_stream(nil, true)
      refute Identity.allows?(Identity.of_stream(no_cert, true), "anyone")
      assert :none = Identity.of_stream(no_cert, false)
    end
  end

  describe "transport rules" do
    test "plaintext only on loopback, and only as an explicit opt-in" do
      insecure = [insecure_loopback: true]
      assert {:ok, [ip: {127, 0, 0, 1}]} = TLS.adapter_opts([ip: {127, 0, 0, 1}] ++ insecure)
      assert {:ok, _} = TLS.adapter_opts([ip: {0, 0, 0, 0, 0, 0, 0, 1}] ++ insecure)

      assert {:error, "ProbeLink without TLS may only bind to loopback, not 0.0.0.0" <> _} =
               TLS.adapter_opts([ip: {0, 0, 0, 0}] ++ insecure)

      assert {:error, "ProbeLink without TLS can't tell probes apart" <> _} =
               TLS.adapter_opts(ip: {127, 0, 0, 1})
    end

    test "on a plaintext link, treatments run on their own only when allowed too" do
      refute TLS.acting?(insecure_loopback: true)
      assert TLS.acting?(insecure_loopback: true, insecure_loopback_act: true)
      assert TLS.acting?(tls: [certfile: "c", keyfile: "k", cacertfile: "ca"])
    end

    test "with TLS, client certificates are required", %{pki: pki} do
      {:ok, opts} =
        TLS.adapter_opts(
          ip: {0, 0, 0, 0},
          tls: Keyword.take(pki.server, [:certfile, :keyfile, :cacertfile])
        )

      ssl = opts[:cred].ssl
      assert ssl[:verify] == :verify_peer
      assert ssl[:fail_if_no_peer_cert] == true
    end

    test "a deny list entry no probe certificate could match stops the healer", %{pki: pki} do
      tls = Keyword.take(pki.server, [:certfile, :keyfile, :cacertfile])
      good = ["spiffe://heals.dev/patient/a", "spiffe://heals.dev/probe/k8s"]
      assert {:ok, _} = TLS.adapter_opts(ip: {127, 0, 0, 1}, tls: tls, deny_ids: good)

      # Another trust domain, a typo in the path, a path too deep: each is a
      # spiffe:// URI (deny_ids/1 takes it) that no accepted identity has.
      for bad <- [
            "spiffe://heals.example/patient/a",
            "spiffe://heals.dev/patients/a",
            "spiffe://heals.dev/patient/a/b",
            "spiffe://heals.dev/patient/"
          ] do
        assert Identity.deny_ids(bad) == [bad]

        assert {:error, "HEALS_DENY_IDS: " <> why} =
                 TLS.adapter_opts(ip: {127, 0, 0, 1}, tls: tls, deny_ids: good ++ [bad])

        assert why =~ inspect(bad)
      end

      # Its own trust domain is the one that counts.
      assert {:ok, _} =
               TLS.adapter_opts(
                 ip: {127, 0, 0, 1},
                 tls: tls,
                 trust_domain: "heals.example",
                 deny_ids: ["spiffe://heals.example/patient/a"]
               )
    end
  end

  describe "over TLS" do
    test "a probe whose certificate names its patient connects and is welcomed", %{
      pki: pki,
      patient: p
    } do
      start_tls_healer(pki)
      start_probe(p, TestPKI.client(pki, "probe", "spiffe://heals.dev/patient/#{p}"))

      eventually(fn -> connected?(p) end, 5_000)
      assert {:ok, %{"process_count" => _}} = Healer.Introspect.query(p, "vm")
    end

    test "a certificate for another patient is refused", %{pki: pki, patient: p} do
      start_tls_healer(pki)
      start_probe(p, TestPKI.client(pki, "probe", "spiffe://heals.dev/patient/someone-else"))

      Process.sleep(800)
      refute connected?(p)
      refute HealProbe.Link.status().status == :ready
    end

    test "a certificate from another CA never gets a session", %{pki: pki, patient: p} do
      start_tls_healer(pki)

      start_probe(
        p,
        TestPKI.client(pki, "probe", "spiffe://heals.dev/patient/#{p}", foreign_ca: true)
      )

      Process.sleep(800)
      refute connected?(p)
    end

    test "failed handshakes write no OTP log line (they come before any authentication)", %{
      pki: pki,
      patient: p
    } do
      start_tls_healer(pki)
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      foreign = TestPKI.client(pki, "probe", "spiffe://heals.dev/patient/#{p}", foreign_ca: true)

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          # No client certificate, one from another CA, and bytes that aren't TLS.
          no_cert = Keyword.drop(raw_ssl(foreign), [:certfile, :keyfile])

          for opts <- [no_cert, raw_ssl(foreign)], opts = [log_level: :none] ++ opts do
            case :ssl.connect(~c"localhost", @port, opts, 5_000) do
              {:ok, sock} -> :ssl.recv(sock, 0, 2_000) && :ssl.close(sock)
              {:error, _} -> :ok
            end
          end

          {:ok, tcp} = :gen_tcp.connect(~c"localhost", @port, [:binary, active: false])
          :ok = :gen_tcp.send(tcp, :binary.copy(<<22, 3, 1, 0, 4, 1, 0, 0, 0>>, 3))
          :gen_tcp.recv(tcp, 0, 2_000)
          :gen_tcp.close(tcp)
          Process.sleep(500)
        end)

      refute log =~ "TLS", log
      refute log =~ "ALERT", log
    end

    test "a certificate that may report for no one has its stream closed at once", %{
      pki: pki,
      patient: p
    } do
      start_tls_healer(pki)
      with_probe_link(deny_ids: ["spiffe://heals.dev/patient/#{p}"])

      channel = channel(TestPKI.client(pki, "stranger", "spiffe://elsewhere.dev/patient/#{p}"))

      # No Hello sent: the healer refuses and closes without waiting for one.
      stream = Heals.V1.ProbeLink.Stub.connect(channel)
      {:ok, replies} = GRPC.Stub.recv(stream, timeout: 2_000)

      assert [{:ok, %{body: {:refusal, %{reason: "not_authorized"}}}}] = Enum.to_list(replies)
      assert Registry.count(Healer.PendingProbeRegistry) == 0
      GRPC.Stub.disconnect(channel)
    end

    test "a denied certificate fails the handshake and holds no connection", %{
      pki: pki,
      patient: p
    } do
      start_tls_healer(pki)
      with_probe_link(deny_ids: ["spiffe://heals.dev/patient/#{p}"])
      client = TestPKI.client(pki, "revoked", "spiffe://heals.dev/patient/#{p}")

      [{:Certificate, der, _}] = client[:certfile] |> File.read!() |> :public_key.pem_decode()
      otp = :public_key.pkix_decode_cert(der, :otp)
      assert {:fail, :certificate_denied} = Connections.verify(otp, :valid_peer, nil)

      # TLS 1.3: the client learns of it on its first read.
      case :ssl.connect(~c"localhost", @port, raw_ssl(client), 5_000) do
        {:ok, sock} -> assert {:error, _} = :ssl.recv(sock, 0, 2_000)
        {:error, _} -> :ok
      end

      assert Registry.count(Healer.ConnectionRegistry) == 0
    end

    test "streams refused for their certificate still take its stream-open tokens", %{
      pki: pki,
      patient: p
    } do
      with_probe_link(stream_opens_per_second: 0.01, stream_opens_burst: 2)
      start_tls_healer(pki)
      channel = channel(TestPKI.client(pki, "stranger", "spiffe://elsewhere.dev/patient/#{p}"))

      reasons =
        for _ <- 1..2 do
          stream = Heals.V1.ProbeLink.Stub.connect(channel)
          {:ok, replies} = GRPC.Stub.recv(stream, timeout: 2_000)
          [{:ok, %{body: {:refusal, %{reason: reason}}}}] = Enum.to_list(replies)
          reason
        end

      assert reasons == ["not_authorized", "not_authorized"]
      stream = Heals.V1.ProbeLink.Stub.connect(channel)

      assert {:error, %GRPC.RPCError{status: 8, message: "too_many_streams" <> _}} =
               GRPC.Stub.recv(stream, timeout: 2_000)

      GRPC.Stub.disconnect(channel)
    end

    test "a session is closed when its client certificate expires", %{pki: pki, patient: p} do
      with_probe_link(idle_timeout_ms: 60_000)
      start_tls_healer(pki)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      soon = Validity.new(DateTime.add(now, -60), DateTime.add(now, 3))

      start_probe(
        p,
        TestPKI.client(pki, "brief", "spiffe://heals.dev/patient/#{p}", validity: soon)
      )

      eventually(fn -> connected?(p) end, 2_500)
      # Within the idle timeout, so nothing but the expiry ends it.
      eventually(fn -> not connected?(p) end, 6_000)
      assert DateTime.compare(DateTime.utc_now(), DateTime.add(now, 3)) != :lt
      Process.sleep(500)
      refute connected?(p)
    end

    test "a new stream on a connection whose certificate has since expired is refused", %{
      pki: pki,
      patient: p
    } do
      start_tls_healer(pki)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      soon = Validity.new(DateTime.add(now, -60), DateTime.add(now, 2))

      channel =
        channel(TestPKI.client(pki, "brief", "spiffe://heals.dev/patient/#{p}", validity: soon))

      Process.sleep(DateTime.diff(DateTime.add(now, 3), DateTime.utc_now(), :millisecond))
      stream = Heals.V1.ProbeLink.Stub.connect(channel)
      {:ok, replies} = GRPC.Stub.recv(stream, timeout: 2_000)

      assert [{:ok, %{body: {:refusal, %{reason: "certificate_expired"}}}}] =
               Enum.to_list(replies)

      # And the connection is closed: it could only have streams refused.
      assert Connections.count({:identity, {:patient, p}}) == 1
      eventually(fn -> Connections.count({:identity, {:patient, p}}) == 0 end, 3_000)
      GRPC.Stub.disconnect(channel)
    end

    test "a session whose certificate is denied while it is open is closed", %{
      pki: pki,
      patient: p
    } do
      with_probe_link(recheck_ms: 200)
      start_tls_healer(pki)
      start_probe(p, TestPKI.client(pki, "later-revoked", "spiffe://heals.dev/patient/#{p}"))
      eventually(fn -> connected?(p) end, 5_000)

      with_probe_link(deny_ids: ["spiffe://heals.dev/patient/#{p}"])
      eventually(fn -> not connected?(p) end, 3_000)
      Process.sleep(500)
      refute connected?(p)
    end

    test "handshakes that never proved the key don't use up the certificate's share", %{
      pki: pki,
      patient: p
    } do
      with_probe_link(max_connections_per_peer: 2)
      start_tls_healer(pki)
      client = TestPKI.client(pki, "victim", "spiffe://heals.dev/patient/#{p}")

      [{:Certificate, cert_der, _}] =
        client[:certfile] |> File.read!() |> :public_key.pem_decode()

      otp = :public_key.pkix_decode_cert(cert_der, :otp)

      # Someone with a copy of the victim's certificate (not its key) stalls
      # handshakes right after the Certificate message: verify_fun ran.
      stalled =
        for _ <- 1..5 do
          spawn(fn ->
            {:valid, _} = Connections.verify(otp, :valid_peer, nil)
            Process.sleep(:infinity)
          end)
        end

      eventually(fn -> Connections.count({:identity, {:patient, p}}) >= 5 end)

      ssl =
        [
          certfile: client[:certfile],
          keyfile: client[:keyfile],
          cacertfile: client[:cacertfile],
          verify: :verify_peer,
          active: false
        ] ++
          HealProtocol.TLS.probe_ssl_opts() ++
          HealProtocol.TLS.verify_healer(HealProtocol.TLS.healer_id())

      # The real probe still connects.
      assert {:ok, sock} = :ssl.connect(~c"localhost", @port, ssl, 5_000)
      assert {:error, :timeout} = :ssl.recv(sock, 0, 500)
      Enum.each(stalled, &Process.exit(&1, :kill))
    end

    test "a certificate holds at most max_connections_per_peer connections", %{
      pki: pki,
      patient: p
    } do
      # Counted once the handshake is done: closing and reopening at once
      # doesn't get past it.
      with_probe_link(max_connections_per_peer: 2)
      start_tls_healer(pki)
      client = TestPKI.client(pki, "many", "spiffe://heals.dev/patient/#{p}")
      other = TestPKI.client(pki, "other", "spiffe://heals.dev/patient/#{p}-other")

      ssl = fn c ->
        [
          certfile: c[:certfile],
          keyfile: c[:keyfile],
          cacertfile: c[:cacertfile],
          verify: :verify_peer,
          active: false
        ] ++
          HealProtocol.TLS.probe_ssl_opts() ++
          HealProtocol.TLS.verify_healer(HealProtocol.TLS.healer_id())
      end

      # TLS 1.3: the server refuses the client's certificate after the
      # client has finished, so a refused connection shows on its first read.
      open = fn c ->
        case :ssl.connect(~c"localhost", @port, ssl.(c), 5_000) do
          {:ok, sock} ->
            case :ssl.recv(sock, 0, 500) do
              {:error, :timeout} -> {:open, sock}
              _ -> :refused
            end

          {:error, _} ->
            :refused
        end
      end

      assert {:open, a} = open.(client)
      assert {:open, _b} = open.(client)
      assert :refused = open.(client)
      # Another certificate has its own share.
      assert {:open, _c} = open.(other)

      # A closed connection gives its place back.
      :ssl.close(a)
      eventually(fn -> match?({:open, _}, open.(client)) end)
    end

    test "a burst of handshakes: at most max_connections_per_peer stay open", %{
      pki: pki,
      patient: p
    } do
      with_probe_link(max_connections_per_peer: 2)
      start_tls_healer(pki)
      client = TestPKI.client(pki, "burst", "spiffe://heals.dev/patient/#{p}")

      results =
        Task.async_stream(
          1..6,
          fn _ -> :ssl.connect(~c"localhost", @port, raw_ssl(client), 5_000) end,
          max_concurrency: 6
        )

      socks = for {:ok, {:ok, sock}} <- results, do: sock

      # (TLS 1.3: the client is done before the server has checked its certificate.)
      Process.sleep(500)
      assert Connections.count({:identity, {:patient, p}}) <= 2

      assert Registry.count_match(
               Healer.ConnectionRegistry,
               {:proven, {:identity, {:patient, p}}},
               :_
             ) <= 2

      Enum.each(socks, &:ssl.close/1)
    end

    test "stalled handshakes: ended after handshake_timeout_ms, a few per address", %{
      pki: pki,
      patient: p
    } do
      with_probe_link(handshake_timeout_ms: 1_000, max_handshakes_per_address: 2)
      start_tls_healer(pki)

      # TCP connections that never send a ClientHello.
      stalled =
        for _ <- 1..3 do
          {:ok, sock} = :gen_tcp.connect(~c"localhost", @port, [:binary, active: false])
          sock
        end

      started = System.monotonic_time(:millisecond)
      # One past the share closes the oldest at once; the others wait...
      # (oldest as the healer accepted them, which needn't be the order of
      # the connects)
      outcomes = Enum.map(stalled, &tcp_recv(&1, 400))

      assert Enum.sort(outcomes) ==
               Enum.sort([{:error, :closed}, {:error, :timeout}, {:error, :timeout}])

      # ...until the handshake timeout, well before Ranch's default 5 s.
      for {sock, {:error, :timeout}} <- Enum.zip(stalled, outcomes) do
        assert {:error, :closed} = :gen_tcp.recv(sock, 0, 3_000)
      end

      assert System.monotonic_time(:millisecond) - started < 2_500

      # A probe still connects, with its share back.
      client = TestPKI.client(pki, "after", "spiffe://heals.dev/patient/#{p}")
      assert {:ok, sock} = :ssl.connect(~c"localhost", @port, raw_ssl(client), 5_000)
      assert {:error, :timeout} = :ssl.recv(sock, 0, 300)
      assert Registry.count(Healer.HandshakeRegistry) == 0
    end

    test "new handshakes past the address's or the endpoint's rate are closed before they start",
         %{pki: pki, patient: p} do
      Throttle.reset()
      on_exit(&Throttle.reset/0)

      with_probe_link(
        handshake_timeout_ms: 15_000,
        handshakes_per_second_per_address: 0.001,
        handshakes_burst_per_address: 2
      )

      start_tls_healer(pki)

      # Two connections that never send a ClientHello take the address's
      # burst...
      stalled =
        for _ <- 1..2 do
          {:ok, sock} = :gen_tcp.connect(~c"localhost", @port, [:binary, active: false])
          sock
        end

      eventually(fn -> Registry.count_match(Healer.HandshakeRegistry, :all, :_) == 2 end)

      # ...and the next is closed at once, before its handshake: it ends
      # neither of them (no eviction), and a probe on the address waits.
      {:ok, over} = :gen_tcp.connect(~c"localhost", @port, [:binary, active: false])
      assert {:error, :closed} = tcp_recv(over, 2_000)
      assert Enum.map(stalled, &tcp_recv(&1, 300)) == [{:error, :timeout}, {:error, :timeout}]
      assert Registry.count_match(Healer.HandshakeRegistry, :all, :_) == 2

      client = TestPKI.client(pki, "rated", "spiffe://heals.dev/patient/#{p}")
      assert {:error, _} = :ssl.connect(~c"localhost", @port, raw_ssl(client), 2_000)
      Enum.each(stalled, &:gen_tcp.close/1)

      # The endpoint's bucket, whatever the address's.
      Throttle.reset()

      with_probe_link(
        handshakes_per_second_per_address: 1_000,
        handshakes_burst_per_address: 1_000,
        handshakes_per_second: 0.001,
        handshakes_burst: 1
      )

      assert {:ok, sock} = :ssl.connect(~c"localhost", @port, raw_ssl(client), 5_000)
      assert {:error, _} = :ssl.connect(~c"localhost", @port, raw_ssl(client), 2_000)
      :ssl.close(sock)
    end

    test "stalled handshakes on a probe's address don't keep it out", %{pki: pki, patient: p} do
      with_probe_link(handshake_timeout_ms: 15_000, max_handshakes_per_address: 2)
      start_tls_healer(pki)

      # The address's share, held by connections that never send a ClientHello.
      stalled =
        for _ <- 1..2 do
          {:ok, sock} = :gen_tcp.connect(~c"localhost", @port, [:binary, active: false])
          sock
        end

      eventually(fn -> Registry.count_match(Healer.HandshakeRegistry, :all, :_) == 2 end)

      # A probe on the same address connects long before they time out: the
      # oldest stalled one gives way.
      client = TestPKI.client(pki, "shared", "spiffe://heals.dev/patient/#{p}")
      assert {:ok, sock} = :ssl.connect(~c"localhost", @port, raw_ssl(client), 1_000)
      assert {:error, :timeout} = :ssl.recv(sock, 0, 300)
      # One stalled connection (the first the listener accepted, which needn't
      # be the first the test opened) is closed, well before the handshake
      # timeout; the other is left alone.
      outcomes = Enum.map(stalled, &tcp_recv(&1, 2_000))
      assert Enum.sort(outcomes) == [{:error, :closed}, {:error, :timeout}]
    end

    test "unfinished handshakes: bounded by wider IPv6 prefixes and in all, the oldest giving way" do
      with_probe_link(
        max_handshakes_per_address: 100,
        max_handshakes_per_ipv6_prefix: [{56, 3}, {48, 4}],
        max_handshakes: 6
      )

      # Four /64s of one /56: the oldest gives way.
      [a1, a2, a3, a4] = for x <- 1..4, do: handshaking({0x2001, 0xDB8, 1, x, 0, 0, 0, 1})
      eventually(fn -> not Process.alive?(a1) end)
      assert Enum.all?([a2, a3, a4], &Process.alive?/1)

      # Another /56 of the same /48: the /48's oldest gives way.
      b1 = handshaking({0x2001, 0xDB8, 1, 0x100, 0, 0, 0, 1})
      assert Enum.all?([a2, a3, a4, b1], &Process.alive?/1)
      b2 = handshaking({0x2001, 0xDB8, 1, 0x200, 0, 0, 0, 1})
      eventually(fn -> not Process.alive?(a2) end)
      assert Enum.all?([a3, a4, b1, b2], &Process.alive?/1)

      # Separate addresses: at most max_handshakes in all, the oldest giving way.
      c = for x <- 1..2, do: handshaking({10, 0, 0, x})
      assert Enum.all?([a3, a4, b1, b2 | c], &Process.alive?/1)
      c3 = handshaking({10, 0, 0, 3})
      eventually(fn -> not Process.alive?(a3) end)
      assert Enum.all?([a4, b1, b2, c3 | c], &Process.alive?/1)
      eventually(fn -> Registry.count_match(Healer.HandshakeRegistry, :all, :_) == 6 end)
    end

    test "the listener's child spec: any other shape stops the healer" do
      assert_raise ArgumentError, fn ->
        Healer.Application.guard_handshakes(Process.get(:no_spec, %{start: :other}), 1_000)
      end

      assert Transport.address({0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001}) ==
               {10, 0, 0, 1}

      ip = {0x2001, 0xDB8, 1, 2, 3, 4, 5, 6}
      assert Transport.address(ip) == Transport.address({0x2001, 0xDB8, 1, 2, 0, 0, 0, 9})
      refute Transport.address(ip) == Transport.address({0x2001, 0xDB8, 1, 3, 3, 4, 5, 6})
      assert Transport.address(ip, 128) == {:v6, 128, 0x20010DB8000100020003000400050006}

      refute Transport.address(ip, 128) ==
               Transport.address({0x2001, 0xDB8, 1, 2, 3, 4, 5, 7}, 128)

      assert Transport.address(ip, 48) == Transport.address({0x2001, 0xDB8, 1, 9, 0, 0, 0, 0}, 48)
    end

    test "a multi-patient probe's session is closed when its patient is taken away", %{
      pki: pki,
      patient: p
    } do
      with_probe_link(recheck_ms: 200, multi_patient_probes: %{"k8s" => [p]})
      start_tls_healer(pki)
      start_probe(p, TestPKI.client(pki, "k8s-narrowed", "spiffe://heals.dev/probe/k8s"))
      eventually(fn -> connected?(p) end, 5_000)

      with_probe_link(multi_patient_probes: %{"k8s" => ["only-this-one"]})
      eventually(fn -> not connected?(p) end, 3_000)
    end

    test "a multi-patient probe connects only for the patients it is allowed", %{
      pki: pki,
      patient: p
    } do
      with_probe_link(multi_patient_probes: %{"k8s" => [p]})
      start_tls_healer(pki)
      start_probe(p, TestPKI.client(pki, "k8s", "spiffe://heals.dev/probe/k8s"))
      eventually(fn -> connected?(p) end, 5_000)

      with_probe_link(multi_patient_probes: %{"k8s" => ["only-this-one"]})
      stop_supervised!(HealProbe)
      eventually(fn -> not connected?(p) end, 5_000)
      start_probe(p, TestPKI.client(pki, "k8s2", "spiffe://heals.dev/probe/k8s"))

      Process.sleep(800)
      refute connected?(p)
    end
  end

  describe "TLS profile (NSA PP-26-4956, CNSA 2.0)" do
    defp handshake(pki, extra) do
      client = TestPKI.client(pki, "hs", "spiffe://heals.dev/patient/hs")

      opts =
        [certfile: client[:certfile], keyfile: client[:keyfile], cacertfile: client[:cacertfile]] ++
          [verify: :verify_peer, alpn_advertised_protocols: ["h2"]] ++ extra

      case :ssl.connect(~c"localhost", @port, opts, 5_000) do
        {:ok, socket} ->
          {:ok, info} = :ssl.connection_information(socket, [:protocol, :selected_cipher_suite])
          :ssl.close(socket)
          {:ok, info}

        {:error, reason} ->
          {:error, reason}
      end
    end

    test "the listener starts without a warning, and offers h2 by ALPN (no NPN: TLS 1.3)", %{
      pki: pki
    } do
      log = ExUnit.CaptureLog.capture_log([level: :warning], fn -> start_tls_healer(pki) end)
      refute log =~ "unknown or invalid"

      client = TestPKI.client(pki, "alpn", "spiffe://heals.dev/patient/alpn")

      opts =
        [certfile: client[:certfile], keyfile: client[:keyfile], cacertfile: client[:cacertfile]] ++
          [verify: :verify_peer, alpn_advertised_protocols: ["h2"]] ++
          HealProtocol.TLS.ssl_opts()

      assert {:ok, socket} = :ssl.connect(~c"localhost", @port, opts, 5_000)
      assert :ssl.negotiated_protocol(socket) == {:ok, "h2"}
      :ssl.close(socket)
    end

    test "our profile negotiates TLS 1.3 with AES-256-GCM / SHA-384", %{pki: pki} do
      start_tls_healer(pki)
      assert {:ok, info} = handshake(pki, HealProtocol.TLS.ssl_opts())
      assert info[:protocol] == :"tlsv1.3"
      assert %{cipher: :aes_256_gcm, prf: :sha384} = info[:selected_cipher_suite]
    end

    test "a client offering only the hybrid post-quantum group connects", %{pki: pki} do
      start_tls_healer(pki)

      assert {:ok, _} =
               handshake(pki, versions: [:"tlsv1.3"], supported_groups: [:secp384r1mlkem1024])
    end

    test "a client offering only pure ML-KEM-1024 (CNSA 2.0) connects", %{pki: pki} do
      start_tls_healer(pki)

      assert {:ok, _} = handshake(pki, versions: [:"tlsv1.3"], supported_groups: [:mlkem1024])
    end

    test "post-quantum groups below CNSA 2.0 strength are refused", %{pki: pki} do
      start_tls_healer(pki)

      for group <- [:x25519mlkem768, :secp256r1mlkem768, :mlkem768, :mlkem512] do
        assert {:error, {:tls_alert, {:insufficient_security, _}}} =
                 handshake(pki, versions: [:"tlsv1.3"], supported_groups: [group]),
               "#{group} must be refused"
      end
    end

    test "TLS 1.2, weaker curves and AES-128 are refused", %{pki: pki} do
      start_tls_healer(pki)

      assert {:error, {:tls_alert, {:protocol_version, _}}} =
               handshake(pki, versions: [:"tlsv1.2"])

      assert {:error, {:tls_alert, {:insufficient_security, _}}} =
               handshake(pki, versions: [:"tlsv1.3"], supported_groups: [:x25519, :secp256r1])

      aes128 =
        :ssl.filter_cipher_suites(:ssl.cipher_suites(:all, :"tlsv1.3"),
          cipher: &(&1 == :aes_128_gcm)
        )

      assert {:error, {:tls_alert, {:insufficient_security, _}}} =
               handshake(pki, versions: [:"tlsv1.3"], ciphers: aes128)
    end

    test "the profile itself" do
      opts = HealProtocol.TLS.ssl_opts()
      assert opts[:versions] == [:"tlsv1.3"]
      assert opts[:supported_groups] == [:secp384r1mlkem1024, :mlkem1024, :secp384r1]
      assert HealProtocol.TLS.groups() == opts[:supported_groups]
      assert [%{cipher: :aes_256_gcm}] = opts[:ciphers]
    end
  end

  defmodule NoCert do
    @moduledoc false
    def get_cert(_payload), do: :undefined
  end
end
