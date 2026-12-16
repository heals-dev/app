defmodule HealProbe.LinkTest do
  @moduledoc "The probe against a fake healer over real gRPC."
  use ExUnit.Case, async: false

  alias Heals.V1

  @moduletag :capture_log
  @port 17_444

  defmodule FakeHealer do
    @moduledoc false
    use GRPC.Server, service: Heals.V1.ProbeLink.Service

    def connect(requests, stream) do
      test = :persistent_term.get({__MODULE__, :test})
      mode = :persistent_term.get({__MODULE__, :mode}, :welcome)

      Enum.reduce_while(requests, nil, fn %V1.ProbeMessage{body: body}, _ ->
        send(test, {:healer_got, body})

        case {body, mode} do
          {{:hello, _}, :refuse} ->
            GRPC.Server.send_reply(stream, %V1.HealerMessage{
              body: {:refusal, %V1.Refusal{reason: "nope", detail: "test"}}
            })

            {:halt, nil}

          {{:hello, h}, :query} ->
            w = %V1.Welcome{session_id: sid(h, "q"), max_batch_size: 500, heartbeat_seconds: 60}
            GRPC.Server.send_reply(stream, %V1.HealerMessage{body: {:welcome, w}})

            ask_queries(stream)

            {:cont, nil}

          {{:hello, h}, ack_mode} when ack_mode in [:ack, :silent, :retry_once] ->
            w = %V1.Welcome{
              session_id: sid(h, "a"),
              max_batch_size: 500,
              heartbeat_seconds: 1,
              protocol_version: "1.2"
            }

            GRPC.Server.send_reply(stream, %V1.HealerMessage{body: {:welcome, w}})
            {:cont, nil}

          {_, results} when results in [:results, :results_ack] ->
            results(body, results, stream)

          {{:hello, h}, :treat} ->
            w = %V1.Welcome{session_id: sid(h, "t"), max_batch_size: 500, heartbeat_seconds: 60}
            GRPC.Server.send_reply(stream, %V1.HealerMessage{body: {:welcome, w}})

            send_treatments(stream, w.session_id)
            {:cont, nil}

          {{:signals, batch}, ack_mode} when ack_mode in [:ack, :retry_once] ->
            ack(stream, batch, ack_mode)
            {:cont, nil}

          {{:hello, h}, :welcome} ->
            w = %V1.Welcome{session_id: sid(h, "1"), max_batch_size: 500, heartbeat_seconds: 1}
            GRPC.Server.send_reply(stream, %V1.HealerMessage{body: {:welcome, w}})
            {:cont, nil}

          _ ->
            {:cont, nil}
        end
      end)
    end

    # A 1.4 healer: results are acknowledged only in :results_ack.
    defp results({:hello, h}, _mode, stream) do
      w = %V1.Welcome{
        session_id: sid(h, "r#{System.unique_integer([:positive])}"),
        max_batch_size: 500,
        heartbeat_seconds: 60,
        protocol_version: "1.4"
      }

      GRPC.Server.send_reply(stream, %V1.HealerMessage{body: {:welcome, w}})
      {:cont, nil}
    end

    defp results({:treatment_result, r}, :results_ack, stream) do
      a = %V1.ResultAck{treatment_id: r.treatment_id, step_index: r.step_index}
      GRPC.Server.send_reply(stream, %V1.HealerMessage{body: {:result_ack, a}})
      {:cont, nil}
    end

    defp results(_body, _mode, _stream), do: {:cont, nil}

    # The healer's session id: the hex of the probe's nonce, ".", a suffix.
    defp sid(%V1.Hello{probe_nonce: nonce}, suffix),
      do: Base.encode16(nonce, case: :lower) <> "." <> suffix

    # Steps are signed for the session the healer just opened.
    defp send_treatments(stream, session) do
      for sign <- :persistent_term.get({__MODULE__, :envelopes}) do
        request = %V1.TreatmentRequest{envelope: sign.(session)}
        GRPC.Server.send_reply(stream, %V1.HealerMessage{body: {:treatment, request}})
      end
    end

    defp ack(stream, batch, mode) do
      retry = mode == :retry_once and not :persistent_term.get({__MODULE__, :retried}, false)
      if retry, do: :persistent_term.put({__MODULE__, :retried}, true)
      ack = %V1.BatchAck{batch_id: batch.batch_id, accepted: length(batch.signals), retry: retry}
      GRPC.Server.send_reply(stream, %V1.HealerMessage{body: {:batch_ack, ack}})
    end

    defp ask_queries(stream) do
      for {id, name, args} <- [
            {"q1", "vm", %{}},
            {"q2", "get_state", %{}},
            {"q3", "top_processes", %{"limit" => 2}}
          ] do
        q = %V1.Query{query_id: id, name: name, args: HealProtocol.JSON.to_struct(args)}
        GRPC.Server.send_reply(stream, %V1.HealerMessage{body: {:query, q}})
      end
    end
  end

  setup do
    :persistent_term.put({FakeHealer, :test}, self())

    on_exit(fn ->
      :persistent_term.erase({FakeHealer, :mode})
      :persistent_term.erase({FakeHealer, :retried})
    end)

    :ok
  end

  defp start_healer do
    start_supervised!(
      {GRPC.Server.Supervisor,
       servers: [FakeHealer], port: @port, start_server: true, adapter_opts: [ip: {127, 0, 0, 1}]},
      id: :fake_healer
    )
  end

  defp start_probe(extra \\ []) do
    start_supervised!(
      {HealProbe,
       [
         patient: "link-test",
         healer: "127.0.0.1:#{@port}",
         insecure_loopback: true,
         remedies: [HealProbe.Remedy.RestartChild],
         flush_ms: 20
       ] ++ extra}
    )
  end

  defp mode(m), do: :persistent_term.put({FakeHealer, :mode}, m)
  defp pending, do: HealProbe.Link.status().pending

  defp signal do
    {:ok, s} = HealCore.Signal.new(patient: "link-test", kind: :crash, source: "w")
    s
  end

  test "an executor that restarts (emptying its nonce store) takes the session with it" do
    start_healer()
    start_probe()
    wait_until(fn -> HealProbe.Link.status().status == :ready end)
    session = HealProbe.Link.status().session_id
    link = Process.whereis(HealProbe.Link)

    Process.exit(Process.whereis(HealProbe.Executor), :kill)

    # A step signed for the old session is a replay on the new one.
    wait_until(fn ->
      pid = Process.whereis(HealProbe.Link)
      is_pid(pid) and pid != link and HealProbe.Link.status().status == :ready
    end)

    assert HealProbe.Link.status().session_id != session
  end

  test "says hello with its remedies, gets welcomed, streams signals and heartbeats" do
    start_healer()
    start_probe()

    assert_receive {:healer_got, {:hello, hello}}, 2_000
    assert hello.patient == "link-test"
    assert hello.probe_kind == "beam"
    assert hello.protocol_version == HealProtocol.version()
    assert [%V1.RemedyDescriptor{name: "restart_child", domain: :DOMAIN_APP}] = hello.remedies

    wait_until(fn -> HealProbe.Link.status().status == :ready end)
    # The session id starts with the hex of the nonce this connection's Hello carried.
    assert byte_size(hello.probe_nonce) == 16

    assert HealProbe.Link.status().session_id ==
             Base.encode16(hello.probe_nonce, case: :lower) <> ".1"

    HealProbe.Collector.push(signal())
    refute HealProbe.Link.status().acks
    assert_receive {:healer_got, {:signals, %V1.SignalBatch{signals: [w], batch_id: 0}}}, 2_000
    assert w.type == "heals.signal.crash"
    assert w.patient == "link-test"
    # A healer that doesn't announce 1.2 gets no batch ids and nothing is kept.
    assert pending() == 0

    assert_receive {:healer_got, {:heartbeat, _}}, 2_500
  end

  test "buffers while the healer is down, then delivers once it's up" do
    start_probe()
    HealProbe.Collector.push(signal())
    Process.sleep(100)
    assert {:error, :not_connected} = HealProbe.Link.send_batch([], 0)
    assert HealProbe.Collector.stats().buffered == 1

    start_healer()
    assert_receive {:healer_got, {:hello, _}}, 5_000
    assert_receive {:healer_got, {:signals, %V1.SignalBatch{signals: [_]}}}, 5_000
  end

  test "a refusal disconnects and backs off instead of hammering the healer" do
    :persistent_term.put({FakeHealer, :mode}, :refuse)
    start_healer()
    start_probe()

    assert_receive {:healer_got, {:hello, _}}, 2_000
    wait_until(fn -> HealProbe.Link.status().status == :disconnected end)
    refute_receive {:healer_got, {:hello, _}}, 1_000
  end

  test "if the healer goes away mid-session, the probe reconnects and delivers what it buffered" do
    start_healer()
    start_probe()
    wait_until(fn -> HealProbe.Link.status().status == :ready end)
    assert_receive {:healer_got, {:hello, _}}
    # Treatments still queued check this: it must read "ended" once the session has.
    live = :sys.get_state(HealProbe.Link).session_live
    assert :atomics.get(live, 1) == 1

    stop_supervised!(:fake_healer)
    wait_until(fn -> HealProbe.Link.status().status != :ready end)
    assert :atomics.get(live, 1) == 0

    HealProbe.Collector.push(signal())
    assert HealProbe.Link.send_batch([], 0) == {:error, :not_connected}

    start_healer()
    assert_receive {:healer_got, {:hello, _}}, 5_000
    assert_receive {:healer_got, {:signals, %V1.SignalBatch{signals: [_]}}}, 5_000
  end

  test "answers the healer's queries, including errors for unknown ones" do
    :persistent_term.put({FakeHealer, :mode}, :query)
    start_healer()
    start_probe()

    assert_receive {:healer_got, {:hello, hello}}, 2_000
    assert hello.queries == HealProbe.Queries.names()

    results =
      for _ <- 1..3, into: %{} do
        assert_receive {:healer_got, {:query_result, r}}, 3_000
        {r.query_id, r}
      end

    assert %{ok: true} = results["q1"]
    assert HealProtocol.JSON.from_struct(results["q1"].result)["process_count"] > 0
    assert %{ok: false, error: "unknown query: get_state"} = results["q2"]
    assert length(HealProtocol.JSON.from_struct(results["q3"].result)["processes"]) == 2
  end

  test "with TLS settings and no reachable healer, the link keeps retrying" do
    start_supervised!(
      {HealProbe,
       patient: "tls-test",
       healer: "127.0.0.1:1",
       tls: [
         certfile: "/nonexistent/c.pem",
         keyfile: "/nonexistent/k.pem",
         cacertfile: "/nonexistent/ca.pem"
       ]}
    )

    Process.sleep(300)
    assert %{status: :disconnected} = HealProbe.Link.status()
  end

  test "a step whose outcome is unknown is not answered" do
    start_healer()
    start_probe()
    wait_until(fn -> HealProbe.Link.status().status == :ready end)
    send(Process.whereis(HealProbe.Link), {:treatment_done, :unknown})
    refute_receive {:healer_got, {:treatment_result, _}}, 300
    assert %{status: :ready} = HealProbe.Link.status()
  end

  test "a treatment that finishes while disconnected is logged, not lost silently" do
    start_probe()
    Process.sleep(100)
    assert %{status: :disconnected} = HealProbe.Link.status()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(
          Process.whereis(HealProbe.Link),
          {:treatment_done, %V1.TreatmentResult{treatment_id: "t-late"}}
        )

        Process.sleep(50)
      end)

    assert log =~ ~S("t-late" finished while disconnected)
  end

  test "send_batch without a link running reports not connected" do
    assert {:error, :not_connected} = HealProbe.Link.send_batch([], 0)
  end

  test "a signed treatment from the healer runs, and its result goes back" do
    pair = HealProtocol.Envelope.generate_keypair(:ml_dsa_87)

    {:ok, sup} =
      Supervisor.start_link([{Agent, fn -> 1 end}], strategy: :one_for_one, name: :link_treat_sup)

    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)

    # Signed before the probe starts, so issued a little ahead: a step issued
    # before the probe's nonce store started is refused (no replay after a
    # restart), and up to 30 s in the future is allowed.
    step = fn index, remedy, params ->
      fn session ->
        now = DateTime.add(DateTime.utc_now(), 5)

        %V1.TreatmentStep{
          treatment_id: "t-link",
          step_index: index,
          patient: "link-test",
          action: :ACTION_APPLY,
          remedy: remedy,
          params: HealProtocol.JSON.to_struct(params),
          issued_at: HealProtocol.Convert.timestamp(now),
          expires_at: HealProtocol.Convert.timestamp(DateTime.add(now, 60)),
          nonce: :crypto.strong_rand_bytes(16),
          # Signed for the session the fake healer's Welcome opened.
          session_id: session
        }
        |> HealProtocol.Envelope.sign("healer-1", pair)
      end
    end

    :persistent_term.put({FakeHealer, :envelopes}, [
      step.(0, "restart_child", %{"supervisor" => "link_treat_sup", "child" => "Elixir.Agent"}),
      step.(1, "drop_tables", %{})
    ])

    on_exit(fn -> :persistent_term.erase({FakeHealer, :envelopes}) end)
    mode(:treat)
    start_healer()
    start_probe(healer_keys: %{"healer-1" => %{algorithm: :ml_dsa_87, public: pair.public}})

    results =
      for _ <- 1..2, into: %{} do
        assert_receive {:healer_got, {:treatment_result, r}}, 5_000
        {r.step_index, r}
      end

    assert %V1.TreatmentResult{treatment_id: "t-link", outcome: :OUTCOME_APPLIED} = results[0]

    assert %V1.TreatmentResult{
             outcome: :OUTCOME_REJECTED,
             reject_reason: :REJECT_REASON_UNKNOWN_REMEDY
           } = results[1]
  end

  describe "treatment results after a reconnect (1.4)" do
    defp done(id, i \\ 0),
      do:
        send(
          Process.whereis(HealProbe.Link),
          {:treatment_done,
           %V1.TreatmentResult{treatment_id: id, step_index: i, outcome: :OUTCOME_APPLIED}}
        )

    defp kept, do: HealProbe.Link.status().kept_results

    # The first message after the Hellos (a failed connect may send one more).
    defp after_hellos do
      receive do
        {:healer_got, {:hello, _}} -> after_hellos()
        {:healer_got, body} -> body
      after
        5_000 -> flunk("nothing after the Hello")
      end
    end

    test "a result carries its session and is kept until the healer acknowledges it" do
      mode(:results_ack)
      start_healer()
      start_probe()
      wait_until(fn -> HealProbe.Link.status().status == :ready end)
      session = HealProbe.Link.status().session_id

      done("t-ack")
      assert_receive {:healer_got, {:treatment_result, r}}, 2_000
      assert %{treatment_id: "t-ack", session_id: ^session} = r
      wait_until(fn -> kept() == 0 end)
    end

    test "an unacknowledged result goes again after a reconnect, unchanged, before batches" do
      mode(:results)
      start_healer()
      start_probe()
      wait_until(fn -> HealProbe.Link.status().status == :ready end)
      old = HealProbe.Link.status().session_id

      done("t-again")
      assert_receive {:healer_got, {:treatment_result, %{treatment_id: "t-again"}}}, 2_000
      assert kept() == 1

      stop_supervised!(:fake_healer)
      wait_until(fn -> HealProbe.Link.status().status != :ready end)
      HealProbe.Collector.push(signal())
      mode(:results_ack)
      start_healer()

      assert {:treatment_result, %{treatment_id: "t-again", session_id: ^old}} = after_hellos()
      refute HealProbe.Link.status().session_id == old
      wait_until(fn -> kept() == 0 end)
    end

    test "a result that finished while disconnected is sent after the reconnect" do
      mode(:results)
      start_healer()
      start_probe()
      wait_until(fn -> HealProbe.Link.status().status == :ready end)

      stop_supervised!(:fake_healer)
      wait_until(fn -> HealProbe.Link.status().status != :ready end)
      done("t-down")
      wait_until(fn -> kept() == 1 end)

      mode(:results_ack)
      start_healer()
      assert_receive {:healer_got, {:treatment_result, %{treatment_id: "t-down"}}}, 5_000
      wait_until(fn -> kept() == 0 end)
    end

    test "at most 16 are kept, one per step" do
      mode(:results)
      start_healer()
      start_probe()
      wait_until(fn -> HealProbe.Link.status().status == :ready end)

      for i <- 1..20, do: done("t-many", i)
      done("t-many", 20)
      wait_until(fn -> kept() == 16 end)
    end

    test "a healer older than 1.4 gets results as before, and nothing is kept" do
      mode(:ack)
      start_healer()
      start_probe()
      wait_until(fn -> HealProbe.Link.status().status == :ready end)

      done("t-old")
      assert_receive {:healer_got, {:treatment_result, %{treatment_id: "t-old"}}}, 2_000
      assert kept() == 0
    end
  end

  describe "delivery acknowledgements" do
    test "batches carry ids and are dropped from pending once acknowledged" do
      mode(:ack)
      start_healer()
      start_probe()
      wait_until(fn -> HealProbe.Link.status().status == :ready end)

      HealProbe.Collector.push(signal())
      assert_receive {:healer_got, {:signals, %V1.SignalBatch{batch_id: 1}}}, 2_000
      HealProbe.Collector.push(signal())
      assert_receive {:healer_got, {:signals, %V1.SignalBatch{batch_id: 2}}}, 2_000
      wait_until(fn -> pending() == 0 end)
    end

    test "an unacknowledged batch is sent again, unchanged, after the healer comes back" do
      mode(:silent)
      start_healer()
      start_probe()
      wait_until(fn -> HealProbe.Link.status().status == :ready end)

      HealProbe.Collector.push(signal())

      assert_receive {:healer_got, {:signals, %V1.SignalBatch{batch_id: 1, signals: [first]}}},
                     2_000

      assert pending() == 1
      assert HealProbe.Collector.stats().buffered == 0

      stop_supervised!(:fake_healer)
      wait_until(fn -> HealProbe.Link.status().status != :ready end)
      mode(:ack)
      start_healer()

      assert_receive {:healer_got, {:hello, _}}, 5_000

      assert_receive {:healer_got, {:signals, %V1.SignalBatch{batch_id: 1, signals: [again]}}},
                     5_000

      assert again.id == first.id
      wait_until(fn -> pending() == 0 end)
    end

    test "an ack asking for a retry sends the batch again at the next heartbeat" do
      mode(:retry_once)
      start_healer()
      start_probe()
      wait_until(fn -> HealProbe.Link.status().status == :ready end)

      HealProbe.Collector.push(signal())
      assert_receive {:healer_got, {:signals, %V1.SignalBatch{batch_id: 1}}}, 2_000
      assert_receive {:healer_got, {:signals, %V1.SignalBatch{batch_id: 1}}}, 3_000
      wait_until(fn -> pending() == 0 end)
    end

    test "pending batches are bounded; the oldest is given up and reported as dropped" do
      mode(:silent)
      start_healer()
      start_probe(max_pending: 2)
      wait_until(fn -> HealProbe.Link.status().status == :ready end)

      for id <- 1..3 do
        HealProbe.Collector.push(signal())
        assert_receive {:healer_got, {:signals, %V1.SignalBatch{batch_id: ^id}}}, 2_000
      end

      assert pending() == 2
      HealProbe.Collector.push(signal())
      assert_receive {:healer_got, {:signals, %V1.SignalBatch{batch_id: 4, dropped: 1}}}, 2_000
    end
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> retry_after(20, fn -> wait_until(fun, tries - 1) end)
    end
  end

  defp retry_after(ms, fun) do
    Process.sleep(ms)
    fun.()
  end

  test "plaintext only to a loopback healer" do
    for addr <- ["localhost:7443", "127.0.0.1:7443", "127.9.9.9:1", "[::1]:7443", "::1"] do
      assert HealProbe.Link.loopback?(addr), addr
    end

    for addr <- [
          "healer.example:7443",
          "10.0.0.1:7443",
          "0.0.0.0:7443",
          "[2001:db8::1]:7443",
          "localhost.evil:1",
          ""
        ] do
      refute HealProbe.Link.loopback?(addr), addr
    end

    Process.flag(:trap_exit, true)

    assert {:error, {:plaintext_needs_loopback, "healer.example:7443"}} =
             GenServer.start_link(HealProbe.Link,
               healer: "healer.example:7443",
               patient: "p",
               insecure_loopback: true
             )
  end

  test "plaintext to a loopback healer needs the explicit insecure_loopback opt-in" do
    Process.flag(:trap_exit, true)

    assert {:error, {:plaintext_needs_opt_in, "127.0.0.1:7443"}} =
             GenServer.start_link(HealProbe.Link, healer: "127.0.0.1:7443", patient: "p")

    assert {:error, {:plaintext_needs_opt_in, "127.0.0.1:7443"}} =
             GenServer.start_link(HealProbe.Link,
               healer: "127.0.0.1:7443",
               patient: "p",
               insecure_loopback: "yes"
             )
  end
end
