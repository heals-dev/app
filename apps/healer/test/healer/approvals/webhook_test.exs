defmodule Healer.Approvals.WebhookTest do
  @moduledoc """
  The webhook channel: signed deliveries with retries to a real local
  receiver, and the signed callback's every refusal.
  """
  use Healer.DataCase, async: false

  import Plug.Test
  import Plug.Conn
  import Healer.ApprovalFixtures

  alias Healer.Approvals
  alias Healer.Approvals.{Approvers, Request, Router, Webhook}
  alias Healer.Approvals.Webhook.Sender
  alias Healer.Ingest.Throttle
  alias Healer.TestRemedies

  @moduletag :capture_log
  @port 17_491
  @secret String.duplicate("s", 32)
  @cb_secret String.duplicate("c", 32)

  defmodule Receiver do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      [test] = :persistent_term.get({__MODULE__, :test}, [nil]) |> List.wrap()

      status =
        Agent.get_and_update(__MODULE__, fn [s | rest] ->
          {s, if(rest == [], do: [s], else: rest)}
        end)

      if test, do: send(test, {:delivery, conn.req_headers, body, status})
      send_resp(conn, status, "ok")
    end
  end

  setup do
    Throttle.reset()
    approvals = Application.get_env(:healer, :approvals)

    Application.put_env(
      :healer,
      :approvals,
      Keyword.merge(approvals,
        webhooks: [
          %{
            id: "oncall",
            url: "http://127.0.0.1:#{@port}/hook?x=1",
            secret: @secret,
            callback_secret: @cb_secret
          }
        ],
        webhook_delivery: [base_ms: 10, max_ms: 20, max_attempts: 3, timeout_ms: 2_000]
      )
    )

    :ok = Webhook.load()
    {:ok, _} = Agent.start_link(fn -> [200] end, name: Receiver)
    :persistent_term.put({Receiver, :test}, self())
    start_supervised!({Bandit, plug: Receiver, ip: {127, 0, 0, 1}, port: @port})

    on_exit(fn ->
      # Deliveries still queued would reach the next test's receiver.
      eventually(fn -> Sender.size() == 0 end, 5_000)
      Application.put_env(:healer, :approvals, approvals)
      :persistent_term.erase({Webhook, :webhooks})
      :persistent_term.erase({Receiver, :test})
      Throttle.reset()
    end)

    :ok
  end

  defp header(headers, name), do: headers |> List.keyfind(name, 0) |> elem(1)

  defp statuses(list), do: Agent.update(Receiver, fn _ -> list end)

  describe "config" do
    test "validate refuses what isn't safe" do
      ok = %{id: "a", url: "https://x.example/h", secret: @secret}
      assert {:ok, [%{patients: ["*"], callback_secret: nil}]} = Webhook.validate([ok])

      for {bad, why} <- [
            {%{ok | id: "A!"}, "id"},
            {%{ok | secret: "short"}, "secret"},
            {Map.put(ok, :callback_secret, "short"), "callback_secret too short"},
            {Map.put(ok, :callback_secret, @secret), "must differ"},
            {%{ok | url: "http://x.example/h"}, "url"},
            {%{ok | url: "ftp://x"}, "url"},
            {%{ok | url: nil}, "url"},
            {Map.put(ok, :patients, []), "patients"},
            {Map.put(ok, :ca_file, "/nope"), "ca_file"},
            {%{id: "a"}, "needs id"}
          ] do
        assert {:error, msg} = Webhook.validate([bad])
        assert msg =~ why
      end

      assert {:error, msg} = Webhook.validate([ok, ok])
      assert msg =~ "unique"
      assert {:ok, [_]} = Webhook.validate([%{ok | url: "http://localhost:1/h"}])
    end

    test "webhooks can come from a JSON file", %{patient: p} do
      path = Path.join(System.tmp_dir!(), "heals-hooks-#{p}.json")

      File.write!(
        path,
        Jason.encode!([%{id: "file", url: "https://h.example/x", secret: @secret, extra: 1}])
      )

      on_exit(fn -> File.rm(path) end)

      Application.put_env(
        :healer,
        :approvals,
        Keyword.merge(Application.get_env(:healer, :approvals), webhooks_file: path)
      )

      assert :ok = Webhook.load()
      assert %{id: "file"} = Webhook.webhook("file")
      File.write!(path, "{}")
      assert {:error, _} = Webhook.load()
      File.write!(path, "[1]")
      assert {:error, _} = Webhook.load()
    end
  end

  describe "deliveries" do
    test "each request and change is posted, signed; a receiver can verify it", %{patient: p} do
      approver!("alice")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)

      assert_receive {:delivery, headers, body, 200}, 2_000
      delivery = header(headers, "heals-delivery")
      ts = header(headers, "heals-timestamp")
      "v1=" <> sig = header(headers, "heals-signature")

      expected =
        :crypto.mac(:hmac, :sha384, @secret, "#{ts}.#{delivery}.#{body}")
        |> Base.encode16(case: :lower)

      assert sig == expected
      assert abs(String.to_integer(ts) - System.os_time(:second)) < 5

      assert %{
               "type" => "dev.heals.approval.requested",
               "webhook" => "oncall",
               "callback" => "/v1/webhooks/oncall/callback",
               "request" => %{"id" => id, "steps_hash" => hash, "state" => "pending"}
             } = Jason.decode!(body)

      assert id == r.id and hash == r.steps_hash
      refute body =~ @secret or body =~ @cb_secret

      :ok = Healer.Healing.approve(t.id, by: "alice")
      assert_receive {:delivery, _, body2, 200}, 2_000
      assert %{"type" => "dev.heals.approval.updated"} = Jason.decode!(body2)
    end

    test "only the webhook's patients", %{patient: p} do
      Application.put_env(
        :healer,
        :approvals,
        Keyword.update!(Application.get_env(:healer, :approvals), :webhooks, fn [h] ->
          [Map.put(h, :patients, ["elsewhere/*"])]
        end)
      )

      :ok = Webhook.load()
      {_t, _r} = waiting(p, TestRemedies.Risky)
      refute_receive {:delivery, _, _, _}, 300
    end

    test "a failed delivery is retried with the same id, then given up", %{patient: p} do
      statuses([500, 503, 200])
      {_t, _r} = waiting(p, TestRemedies.Risky)
      assert_receive {:delivery, h1, _, 500}, 2_000
      assert_receive {:delivery, h2, _, 503}, 2_000
      assert_receive {:delivery, h3, _, 200}, 2_000
      ids = Enum.map([h1, h2, h3], &header(&1, "heals-delivery"))
      assert length(Enum.uniq(ids)) == 1

      statuses([500])
      {_t, _r} = waiting(p, TestRemedies.Risky)
      for _ <- 1..3, do: assert_receive({:delivery, _, _, 500}, 2_000)
      refute_receive {:delivery, _, _, _}, 200
      assert Sender.size() == 0
    end

    test "the queue is bounded" do
      approvals = Application.get_env(:healer, :approvals)

      Application.put_env(
        :healer,
        :approvals,
        Keyword.put(approvals, :webhook_delivery, max_queue: 0)
      )

      Sender.enqueue(hd(Webhook.webhooks()), %{"x" => 1})
      assert Sender.size() == 0
      refute_receive {:delivery, _, _, _}, 200
    end

    test "one slow receiver holds neither every slot nor the whole queue" do
      approvals = Application.get_env(:healer, :approvals)

      Application.put_env(
        :healer,
        :approvals,
        Keyword.put(approvals, :webhook_delivery,
          max_queue: 3,
          max_queue_per_webhook: 2,
          max_concurrency: 2,
          max_attempts: 1,
          timeout_ms: 1_500
        )
      )

      # A receiver that accepts and never answers.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      on_exit(fn -> :gen_tcp.close(listen) end)
      slow = %{id: "slow", url: "http://127.0.0.1:#{port}/", secret: @secret}

      for i <- 1..3, do: Sender.enqueue(slow, %{"n" => i})
      Sender.enqueue(hd(Webhook.webhooks()), %{"x" => 1})

      # The healthy webhook gets its event at once, not after the slow ones.
      assert_receive {:delivery, _, ~s({"x":1}), 200}, 1_000
    end

    test "one patient's events can't fill a shared webhook's queue; newer ones replace" do
      approvals = Application.get_env(:healer, :approvals)

      Application.put_env(
        :healer,
        :approvals,
        Keyword.put(approvals, :webhook_delivery,
          max_queue: 100,
          max_queue_per_webhook: 10,
          max_queue_per_patient: 2,
          max_concurrency: 1,
          max_attempts: 1,
          timeout_ms: 3_000
        )
      )

      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      on_exit(fn -> :gen_tcp.close(listen) end)
      shared = %{id: "shared", url: "http://127.0.0.1:#{port}/", secret: @secret}

      for i <- 1..5,
          do: Sender.enqueue(shared, %{"n" => i}, %{patient: "noisy", request: "n#{i}"})

      Sender.enqueue(shared, %{"x" => 1}, %{patient: "quiet", request: "q1"})
      assert Sender.size() == 3

      # A newer event about a request still waiting takes its place.
      Sender.enqueue(shared, %{"x" => 2}, %{patient: "quiet", request: "q1"})
      assert Sender.size() == 3
    end

    test "one sender's events for many patients can't fill a shared webhook's queue" do
      approvals = Application.get_env(:healer, :approvals)
      on_exit(fn -> Application.put_env(:healer, :approvals, approvals) end)

      Application.put_env(
        :healer,
        :approvals,
        Keyword.put(approvals, :webhook_delivery,
          max_queue: 100,
          max_queue_per_webhook: 50,
          max_queue_per_patient: 5,
          max_queue_per_principal: 3,
          max_concurrency: 1,
          max_attempts: 1,
          timeout_ms: 3_000
        )
      )

      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      on_exit(fn -> :gen_tcp.close(listen) end)
      shared = %{id: "shared-p", url: "http://127.0.0.1:#{port}/", secret: @secret}

      for i <- 1..10,
          do:
            Sender.enqueue(shared, %{"n" => i}, %{
              patient: "p#{i}",
              principal: "probe:many",
              request: "m#{i}"
            })

      # Past its share, each further patient of the sender gets in only
      # below its fair share, and never past twice the share.
      assert Sender.size() == 6
      Sender.enqueue(shared, %{"x" => 1}, %{patient: "q", principal: "patient:q", request: "q1"})
      assert Sender.size() == 7
    end

    test "a patient's share of a webhook's queue is shared fairly between executors" do
      approvals = Application.get_env(:healer, :approvals)
      on_exit(fn -> Application.put_env(:healer, :approvals, approvals) end)

      Application.put_env(
        :healer,
        :approvals,
        Keyword.put(approvals, :webhook_delivery,
          max_queue: 100,
          max_queue_per_webhook: 50,
          max_queue_per_patient: 2,
          max_queue_per_principal: 50,
          max_concurrency: 1,
          max_attempts: 1,
          timeout_ms: 3_000
        )
      )

      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      on_exit(fn -> :gen_tcp.close(listen) end)
      shared = %{id: "shared-e", url: "http://127.0.0.1:#{port}/", secret: @secret}

      about = fn executor, origin, i ->
        %{
          patient: "p",
          principal: "patient:p",
          executor: executor,
          origin: origin,
          request: "#{executor}-#{origin}-#{i}"
        }
      end

      # The patient's own runbooks fill its share...
      for i <- 1..4, do: Sender.enqueue(shared, %{"n" => i}, about.("patient", "runbook", i))
      assert Sender.size() == 2

      # ...and the operator probe's treatment of it, and a person's, still
      # get their events through.
      Sender.enqueue(shared, %{"k" => 1}, about.("probe:k8s", "runbook", 1))
      Sender.enqueue(shared, %{"o" => 1}, about.("patient", "operator", 1))
      assert Sender.size() == 4
      Sender.enqueue(shared, %{"n" => 5}, about.("patient", "runbook", 5))
      assert Sender.size() == 4
    end

    test "an attempt that can't connect, or to https, is an error" do
      h = %{hd(Webhook.webhooks()) | url: "http://127.0.0.1:1/h"}
      assert {:error, _} = Sender.post(%{id: "d", webhook: h, body: "{}", attempt: 1})
      h = %{h | url: "https://127.0.0.1:1/h", ca_file: nil}
      assert {:error, _} = Sender.post(%{id: "d", webhook: h, body: "{}", attempt: 1})
      assert Sender.backoff(1) >= 10
    end

    test "a channel that raises is logged and skipped" do
      approvals = Application.get_env(:healer, :approvals)
      Application.put_env(:healer, :approvals, Keyword.put(approvals, :channels, [__MODULE__]))
      assert :ok = Approvals.Channel.notify(:requested, %{})
    end
  end

  def deliver(_event, _request), do: raise("boom")

  describe "callbacks" do
    defp callback(params, opts \\ []) do
      secret = Keyword.get(opts, :secret, @cb_secret)
      hook = Keyword.get(opts, :hook, "oncall")

      sig =
        :crypto.mac(:hmac, :sha384, secret, Webhook.callback_string(hook, params))
        |> Base.encode16(case: :lower)

      conn(:post, "/v1/webhooks/#{hook}/callback", Jason.encode!(params))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("heals-signature", Keyword.get(opts, :sig, "v1=" <> sig))
      |> Router.call(Router.init([]))
    end

    defp params(r, approver, decision \\ "approve") do
      %{
        "request_id" => r.id,
        "steps_hash" => r.steps_hash,
        "decision" => decision,
        "approver" => approver,
        "timestamp" => System.os_time(:second),
        "nonce" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
        "reason" => "via on-call\nsecond line"
      }
    end

    test "a signed answer relays a named approver's decision", %{patient: p} do
      approver!("carol", ["*=approve"], ["oncall"])
      degraded(p)
      {_t, r} = waiting(p, TestRemedies.Risky)

      conn = callback(params(r, "carol"))
      assert conn.status == 200
      assert %{"state" => "approved"} = Jason.decode!(conn.resp_body)

      assert [%{channel: "webhook:oncall", relayed: true, reason: "via on-call\nsecond line"}] =
               Approvals.decisions(Repo.get!(Request, r.id))
    end

    test "every refusal", %{patient: p} do
      approver!("carol", ["*=approve"], ["oncall"])
      approver!("dave", ["*=approve"])
      approver!("erin", ["elsewhere=approve"], ["oncall"])
      degraded(p)
      {_t, r} = waiting(p, TestRemedies.Risky)
      good = params(r, "carol")

      refused = fn conn, status, text ->
        assert conn.status == status
        assert conn.resp_body =~ text
      end

      refused.(callback(good, secret: String.duplicate("x", 32)), 401, "bad_signature")
      refused.(callback(good, sig: "v1=zz"), 401, "bad_signature")
      refused.(callback(good, sig: "nope"), 401, "bad_signature")
      refused.(callback(good, hook: "other"), 403, "unknown_webhook")
      refused.(callback(%{good | "timestamp" => good["timestamp"] - 301}), 401, "stale")
      refused.(callback(%{good | "timestamp" => good["timestamp"] + 301}), 401, "stale")
      refused.(callback(%{good | "nonce" => "short"}), 400, "invalid")
      refused.(callback(%{good | "decision" => "maybe"}), 400, "invalid")
      refused.(callback(%{good | "approver" => "Not Valid"}), 400, "invalid")
      refused.(callback(%{good | "steps_hash" => "abc"}), 400, "invalid")
      refused.(callback(%{good | "request_id" => "x"}), 400, "invalid")
      refused.(callback(params(r, "nobody")), 403, "unknown_approver")
      # A revoked approver's answers can't be relayed either.
      approver!("frank", ["*=approve"], ["oncall"])
      :ok = Approvers.revoke("frank", by: "test")
      refused.(callback(params(r, "frank")), 403, "unknown_approver")
      refused.(callback(params(r, "dave")), 403, "not_relayed")
      refused.(callback(params(r, "erin")), 403, "forbidden")

      refused.(
        callback(%{params(r, "carol") | "steps_hash" => String.duplicate("0", 96)}),
        409,
        "stale_steps"
      )

      refused.(
        callback(params(r, "carol", "deny") |> Map.delete("reason")),
        422,
        "reason_required"
      )

      # Signed and fresh, once.
      assert callback(good).status == 200
      refused.(callback(good), 409, "replayed")
    end

    test "a callback signed before the approver's revocation doesn't count once it is restored",
         %{patient: p} do
      approver!("carol", ["*=approve"], ["oncall"])
      degraded(p)
      {_t, r} = waiting(p, TestRemedies.Risky)

      # Signed now, then carol is revoked and restored before it arrives.
      early = params(r, "carol")
      :ok = Approvers.revoke("carol", by: "test")
      approver!("carol", ["*=approve"], ["oncall"])

      conn = callback(early)
      assert conn.status == 403
      assert conn.resp_body =~ "unknown_approver"

      # The answer's sign-in carries the signed time, checked again when decided.
      nb = Approvers.get("carol").not_before
      auth = %{method: "webhook_signature", issued_at: DateTime.to_unix(nb)}
      assert Approvers.current("carol", auth) == nil
      later = %{auth | issued_at: DateTime.to_unix(nb) + Webhook.skew() + 1}
      assert %{id: "carol"} = Approvers.current("carol", later)
    end

    test "a signed callback gets through an address flooded by unsigned requests", %{
      patient: p
    } do
      api = Application.get_env(:healer, :approvals_api)
      on_exit(fn -> Application.put_env(:healer, :approvals_api, api) end)

      Application.put_env(:healer, :approvals_api,
        rate_limit: [per_address_per_second: 0.001, per_address_burst: 2]
      )

      approver!("carol", ["*=approve"], ["oncall"])
      degraded(p)
      {_t, r} = waiting(p, TestRemedies.Risky)

      for _ <- 1..2, do: conn(:get, "/nope") |> Router.call(Router.init([]))
      assert %{status: 429} = conn(:get, "/nope") |> Router.call(Router.init([]))

      # Unsigned, wrongly signed, or for no configured webhook: 429.
      assert callback(params(r, "carol"), sig: "v1=00").status == 429
      assert callback(params(r, "carol"), secret: String.duplicate("x", 32)).status == 429
      assert callback(params(r, "carol"), hook: "other").status == 429

      # Signed: through, within the webhook's own bucket.
      conn = callback(params(r, "carol"))
      assert conn.status == 200
      assert %{"state" => "approved"} = Jason.decode!(conn.resp_body)
    end

    test "a callback with no signature, or a body that isn't an object", %{patient: p} do
      approver!("carol", ["*=approve"], ["oncall"])
      {_t, r} = waiting(p, TestRemedies.Risky)

      conn =
        conn(:post, "/v1/webhooks/oncall/callback", Jason.encode!(params(r, "carol")))
        |> Router.call(Router.init([]))

      assert conn.status == 401

      conn =
        conn(:post, "/v1/webhooks/oncall/callback", "[1]")
        |> put_req_header("heals-signature", "v1=00")
        |> Router.call(Router.init([]))

      assert conn.status == 400

      conn =
        conn(:post, "/v1/webhooks/oncall/callback", String.duplicate("x", 20_000))
        |> Router.call(Router.init([]))

      assert conn.status == 413
    end

    test "with the webhook channel off, its callbacks are refused", %{patient: p} do
      approver!("carol", ["*=approve"], ["oncall"])
      degraded(p)
      {_t, r} = waiting(p, TestRemedies.Risky)
      approvals = Application.get_env(:healer, :approvals)

      Application.put_env(
        :healer,
        :approvals,
        Keyword.put(approvals, :channels, [Approvals.Channel.API])
      )

      assert %{status: 403, resp_body: b} = callback(params(r, "carol"))
      assert b =~ "unknown_webhook"
      assert [] = Approvals.decisions(Repo.get!(Request, r.id))

      Application.put_env(:healer, :approvals, approvals)
      assert %{status: 200} = callback(params(r, "carol"))
    end

    test "a webhook without a callback secret takes no answers", %{patient: p} do
      Application.put_env(
        :healer,
        :approvals,
        Keyword.update!(Application.get_env(:healer, :approvals), :webhooks, fn [h] ->
          [%{h | callback_secret: nil}]
        end)
      )

      :ok = Webhook.load()
      approver!("carol", ["*=approve"], ["oncall"])
      {_t, r} = waiting(p, TestRemedies.Risky)
      assert callback(params(r, "carol")).status == 403
      assert {:error, :invalid} = Webhook.verify(%{})
    end

    test "the webhook's patients bound what it may answer", %{patient: p} do
      Application.put_env(
        :healer,
        :approvals,
        Keyword.update!(Application.get_env(:healer, :approvals), :webhooks, fn [h] ->
          [Map.put(h, :patients, ["elsewhere"])]
        end)
      )

      :ok = Webhook.load()
      approver!("carol", ["*=approve"], ["oncall"])
      degraded(p)
      {_t, r} = waiting(p, TestRemedies.Risky)
      assert %{status: 403, resp_body: b} = callback(params(r, "carol"))
      assert b =~ "forbidden"
    end

    test "with two approvals needed, relays alone can't complete it", %{patient: p} do
      approver!("carol", ["*=approve"], ["oncall"])
      approver!("frank", ["*=approve"], ["oncall"])
      approver!("alice")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Purge)

      assert %{"remaining" => 1} =
               callback(params(r, "carol")) |> Map.get(:resp_body) |> Jason.decode!()

      assert %{status: 403, resp_body: b} = callback(params(r, "frank"))
      assert b =~ "needs_direct_approver"
      assert :ok = Healer.Healing.approve(t.id, by: "alice")
    end

    test "a relayed approval stops counting once its webhook may no longer relay", %{
      patient: p
    } do
      approver!("carol", ["*=approve"], ["oncall"])
      approver!("alice")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Purge)

      assert %{"remaining" => 1} =
               callback(params(r, "carol")) |> Map.get(:resp_body) |> Jason.decode!()

      # The operator withdraws the relay: carol's relayed approval is void.
      {:ok, _} = Approvers.save("carol", by: "test", roles: ["*=approve"], relays: [])
      assert {:waiting, 1} = Healer.Healing.approve(t.id, by: "alice")

      # Listed again but with the webhook channel off: still void.
      {:ok, _} = Approvers.save("carol", by: "test", roles: ["*=approve"], relays: ["oncall"])
      approvals = Application.get_env(:healer, :approvals)
      Application.put_env(:healer, :approvals, Keyword.put(approvals, :channels, []))
      assert %{"remaining" => 1} = Approvals.present(Repo.get!(Request, r.id))
    end

    test "a relayed approval stops counting once its webhook is removed or no longer covers the patient",
         %{patient: p} do
      approver!("carol", ["*=approve"], ["oncall"])
      degraded(p)
      {_t, r} = waiting(p, TestRemedies.Purge)

      assert %{"remaining" => 1} =
               callback(params(r, "carol")) |> Map.get(:resp_body) |> Jason.decode!()

      approvals = Application.get_env(:healer, :approvals)
      [h] = approvals[:webhooks]
      on_exit(fn -> Webhook.load() end)

      for withdrawn <- [[], [%{h | callback_secret: nil}], [Map.put(h, :patients, ["elsewhere"])]] do
        Application.put_env(:healer, :approvals, Keyword.put(approvals, :webhooks, withdrawn))
        :ok = Webhook.load()

        assert %{"remaining" => 2} = Approvals.present(Repo.get!(Request, r.id)),
               inspect(withdrawn)
      end

      Application.put_env(:healer, :approvals, approvals)
      :ok = Webhook.load()
      assert %{"remaining" => 1} = Approvals.present(Repo.get!(Request, r.id))
    end

    test "nonces are bounded per webhook, and old ones pruned", %{patient: p} do
      approver!("carol", ["*=approve"], ["oncall"])
      {_t, r} = waiting(p, TestRemedies.Risky)
      now = DateTime.utc_now()

      Repo.insert_all(
        Approvals.Nonce,
        for(i <- 1..10_000, do: %{webhook: "oncall", nonce: "n#{i}", expires_at: now})
      )

      assert %{status: 503} = callback(params(r, "carol"))
      Approvals.sweep()
      assert Repo.aggregate(Approvals.Nonce, :count) == 0
    end

    test "callbacks are rate-limited per webhook", %{patient: p} do
      api = Application.get_env(:healer, :approvals_api)
      on_exit(fn -> Application.put_env(:healer, :approvals_api, api) end)

      Application.put_env(:healer, :approvals_api,
        rate_limit: [per_token_per_second: 0.001, per_token_burst: 1]
      )

      approver!("carol", ["*=approve"], ["oncall"])
      approver!("dave", ["*=approve"], ["oncall"])
      degraded(p)
      {_t, r} = waiting(p, TestRemedies.Purge)

      # Unsigned requests and unknown webhook ids spend nothing of the
      # webhook's bucket (only the address's), and make no bucket.
      for _ <- 1..3 do
        assert %{status: 401} = callback(params(r, "carol"), sig: "v1=00")
        assert %{status: 403} = callback(params(r, "carol"), hook: "nope")
      end

      assert [] =
               :ets.match(Healer.Ingest.Throttle.Buckets, {{:approvals_hook, :_}, :_, :_, :_, :_})

      assert [] =
               :ets.match(
                 Healer.Ingest.Throttle.OpenBuckets,
                 {{:approvals_hook, :_}, :_, :_, :_, :_}
               )

      assert %{status: 200} = callback(params(r, "carol"))
      assert %{status: 429} = callback(params(r, "dave"))
    end
  end

  test "describe" do
    assert %{name: "webhook", delivers: true, answers: true} = Webhook.describe()
  end
end
