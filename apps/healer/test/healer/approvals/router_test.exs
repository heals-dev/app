defmodule Healer.Approvals.RouterTest do
  @moduledoc "The approvals API: tokens, roles, limits, and answers through it."
  use Healer.DataCase, async: false

  import Plug.Test
  import Plug.Conn
  import Ecto.Query, only: [from: 2]
  import Healer.ApprovalFixtures

  alias Healer.Approvals.{Approvers, Router, Transport}
  alias Healer.Healing
  alias Healer.Healing.{IntentEntry, Security, Treatment}
  alias Healer.Ingest.Throttle
  alias Healer.TestRemedies

  @moduletag :capture_log
  @opts Router.init([])

  setup do
    Throttle.reset()
    api = Application.get_env(:healer, :approvals_api)
    healing = Application.fetch_env!(:healer, :healing)

    on_exit(fn ->
      Application.put_env(:healer, :approvals_api, api)
      Application.put_env(:healer, :healing, healing)
      Throttle.reset()
    end)

    :ok
  end

  defp token(id, roles \\ ["*=approve"]) do
    approver!(id, roles)
    {:ok, token} = Approvers.issue_token(id, by: "test")
    token
  end

  defp call(method, path, token, body \\ nil) do
    conn =
      conn(method, path, body && Jason.encode!(body))
      |> put_req_header("content-type", "application/json")

    conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn
    Router.call(conn, @opts)
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  describe "grants" do
    defp later, do: DateTime.utc_now() |> DateTime.add(7200) |> DateTime.to_iso8601()

    defp grant_body(patients, extra \\ %{}),
      do:
        Map.merge(
          %{
            "patients" => patients,
            "remedies" => ["risky"],
            "max_level" => 3,
            "until" => later(),
            "max_heals" => 2,
            "reason" => "weekend"
          },
          extra
        )

    test "made, listed with a digest, and revoked by the patient's people" do
      alice = token("alice", ["shop/*=approve"])
      other = token("other", ["elsewhere=approve"])

      conn = call(:post, "/v1/grants", alice, grant_body(["shop/a"]))
      assert conn.status == 201
      %{"id" => id, "state" => "active", "signed_by" => [%{"id" => "alice"}]} = json(conn)

      assert %{"grants" => [%{"id" => ^id}]} = call(:get, "/v1/grants", alice) |> json()
      assert %{"grants" => []} = call(:get, "/v1/grants", other) |> json()
      assert %{"id" => ^id, "digest" => []} = call(:get, "/v1/grants/#{id}", alice) |> json()
      assert call(:get, "/v1/grants/#{id}", other).status == 404

      assert call(:post, "/v1/grants/#{id}/revoke", alice, %{}).status == 422
      assert call(:post, "/v1/grants/#{id}/revoke", other, %{"reason" => "x"}).status == 404

      assert %{"state" => "revoked"} =
               call(:post, "/v1/grants/#{id}/revoke", alice, %{"reason" => "back"}) |> json()

      assert call(:post, "/v1/grants/#{id}/revoke", alice, %{"reason" => "again"}).status == 409
    end

    test "checked: forbidden outside one's patients, bounded, two signers when risky" do
      alice = token("alice", ["shop/*=approve"])
      bob = token("bob", ["shop/*=approve"])
      deny = token("dan", ["*=deny"])

      assert call(:post, "/v1/grants", deny, grant_body(["shop/a"])).status == 403
      assert call(:post, "/v1/grants", alice, grant_body(["other"])).status == 403

      assert %{"error" => "until_too_far"} =
               call(
                 :post,
                 "/v1/grants",
                 alice,
                 grant_body(["shop/a"], %{
                   "until" =>
                     DateTime.utc_now() |> DateTime.add(40 * 86_400) |> DateTime.to_iso8601()
                 })
               )
               |> json()

      assert call(:post, "/v1/grants", alice, "nope").status in [400, 422]

      conn = call(:post, "/v1/grants", alice, grant_body(["shop/a"], %{"forward_only" => true}))
      %{"id" => id, "state" => "awaiting_signer"} = json(conn)
      assert call(:post, "/v1/grants/#{id}/sign", alice, %{}).status == 409
      assert call(:post, "/v1/grants/#{id}/sign", deny, %{}).status in [403, 404]
      assert %{"state" => "active"} = call(:post, "/v1/grants/#{id}/sign", bob, %{}) |> json()
    end

    test "odd bodies and unknown grants" do
      alice = token("alice", ["shop/*=approve"])
      unknown = Ecto.UUID.generate()
      assert call(:post, "/v1/grants", alice, ["a"]).status == 400
      assert call(:post, "/v1/grants/#{unknown}/sign", alice, %{}).status == 404
      assert call(:post, "/v1/grants/#{unknown}/sign", alice, ["a"]).status == 400
      assert call(:post, "/v1/grants/#{unknown}/revoke", alice, %{"reason" => "x"}).status == 404
      assert call(:post, "/v1/grants/#{unknown}/revoke", alice, ["a"]).status == 400
      assert call(:get, "/v1/grants/not-a-uuid", alice).status == 404
      assert call(:get, "/v1/grants", nil).status == 401
    end

    test "an approval may ask for a case grant; a denial may not" do
      alice = token("alice")
      degraded("shop/c")
      {_t, r} = waiting("shop/c", TestRemedies.Risky)

      assert %{"error" => "invalid_grant"} =
               call(:post, "/v1/approvals/#{r.id}/deny", alice, %{
                 "reason" => "no",
                 "grant" => %{"until" => later(), "max_heals" => 1}
               })
               |> json()

      assert %{"error" => "invalid_max_heals"} =
               call(:post, "/v1/approvals/#{r.id}/approve", alice, %{
                 "steps_hash" => r.steps_hash,
                 "grant" => %{"until" => later(), "max_heals" => 0}
               })
               |> json()

      # An operator's proposal: approved, but no case grant is made for it.
      assert %{"state" => "approved"} =
               call(:post, "/v1/approvals/#{r.id}/approve", alice, %{
                 "steps_hash" => r.steps_hash,
                 "grant" => %{"until" => later(), "max_heals" => 1}
               })
               |> json()
               |> Map.take(["state", "grant"])
    end
  end

  test "healthz needs nothing" do
    assert %{status: 200, resp_body: "ok"} = call(:get, "/healthz", nil)
    assert %{status: 404} = call(:get, "/nope", nil)
  end

  test "every other request needs a valid token; failures are throttled per address" do
    assert %{status: 401} = call(:get, "/v1/approvals", nil)
    assert %{status: 401} = call(:get, "/v1/approvals", "heals_nope")
    t = token("alice")
    assert %{status: 200} = call(:get, "/v1/whoami", t)

    for _ <- 1..8, do: call(:get, "/v1/whoami", "wrong")
    assert %{status: 429} = call(:get, "/v1/whoami", "wrong")
    # A valid token still gets through from the same address.
    assert %{status: 200} = call(:get, "/v1/whoami", t)
  end

  test "wrong tokens cost no key derivation for unknown ids, nor past the lockout" do
    approvals = Application.get_env(:healer, :approvals, [])
    on_exit(fn -> Application.put_env(:healer, :approvals, approvals) end)
    # A derivation slow enough to see (about a second).
    Application.put_env(:healer, :approvals, Keyword.put(approvals, :token_iterations, 5_000_000))
    t = token("alice")
    ["heals", cred, secret] = String.split(t, "_", parts: 3)
    wrong = "heals_#{cred}_" <> String.duplicate("A", String.length(secret))
    unknown = "heals_" <> String.duplicate("0", 24) <> "_" <> secret

    timed = fn token ->
      {us, conn} = :timer.tc(fn -> call(:get, "/v1/whoami", token) end)
      {div(us, 1000), conn.status}
    end

    # An id that names no credential: refused without deriving.
    assert {ms, 401} = timed.(unknown)
    assert ms < 300, "unknown id took #{ms} ms"

    # Locked out: further guesses at an active id are refused before any
    # derivation once its bucket is spent.
    for _ <- 1..10, do: Throttle.failed({:approvals, {127, 0, 0, 1}})
    _ = Throttle.take({:approvals_guess, cred, {127, 0, 0, 1}}, 100, 0.001, 20, :open)
    assert {ms, 429} = timed.(wrong)
    assert ms < 300, "locked-out guess took #{ms} ms"
    assert {ms, 429} = timed.(unknown)
    assert ms < 300, "locked-out unknown id took #{ms} ms"
  end

  test "a proven token past its credential's bucket costs no key derivation, from any address" do
    approvals = Application.get_env(:healer, :approvals, [])
    on_exit(fn -> Application.put_env(:healer, :approvals, approvals) end)
    # A derivation slow enough to see (about a second).
    Application.put_env(:healer, :approvals, Keyword.put(approvals, :token_iterations, 5_000_000))

    Application.put_env(:healer, :approvals_api,
      rate_limit: [per_token_per_second: 0.001, per_token_burst: 1]
    )

    t = token("alice")

    from = fn last ->
      {us, conn} =
        :timer.tc(fn ->
          conn(:get, "/v1/whoami")
          |> Map.put(:remote_ip, {10, 0, 0, last})
          |> put_req_header("authorization", "Bearer " <> t)
          |> Router.call(@opts)
        end)

      {div(us, 1000), conn.status}
    end

    assert {_, 200} = from.(1)

    for last <- 2..4 do
      assert {ms, 429} = from.(last)
      assert ms < 300, "a proven token past its bucket took #{ms} ms"
    end
  end

  test "personal-token derivations run a few at once for all addresses" do
    approvals = Application.get_env(:healer, :approvals, [])
    on_exit(fn -> Application.put_env(:healer, :approvals, approvals) end)
    Application.put_env(:healer, :approvals, Keyword.put(approvals, :token_iterations, 5_000_000))

    Application.put_env(:healer, :approvals_api,
      rate_limit: [token_checks_at_once: 1, token_checks_wait_ms: 100]
    )

    tokens = [token("alice"), token("bob")]

    statuses =
      tokens
      |> Enum.with_index(1)
      |> Enum.map(fn {t, last} ->
        Task.async(fn ->
          conn(:get, "/v1/whoami")
          |> Map.put(:remote_ip, {10, 0, 1, last})
          |> put_req_header("authorization", "Bearer " <> t)
          |> Router.call(@opts)
          |> Map.fetch!(:status)
        end)
      end)
      |> Task.await_many(30_000)

    # One derives (about a second); the other finds no slot within 100 ms.
    assert Enum.sort(statuses) == [200, 429]
  end

  test "wrong tokens from a locked-out address don't spend the approver's own bucket" do
    Application.put_env(:healer, :approvals_api,
      rate_limit: [
        per_address_per_second: 0.001,
        per_address_burst: 1_000,
        per_token_per_second: 0.001,
        per_token_burst: 3
      ]
    )

    t = token("alice")
    ["heals", cred, secret] = String.split(t, "_", parts: 3)
    wrong = "heals_#{cred}_" <> String.duplicate("A", String.length(secret))

    for _ <- 1..10, do: Throttle.failed({:approvals, {127, 0, 0, 1}})
    for _ <- 1..5, do: assert(%{status: 429} = call(:get, "/v1/whoami", wrong))

    # Alice, from elsewhere, still has her whole bucket.
    for _ <- 1..3 do
      conn =
        conn(:get, "/v1/whoami")
        |> Map.put(:remote_ip, {10, 0, 0, 7})
        |> put_req_header("authorization", "Bearer " <> t)
        |> Router.call(@opts)

      assert conn.status == 200
    end
  end

  test "a revoked token stops working at once" do
    t = token("alice")
    assert %{status: 200} = call(:get, "/v1/whoami", t)
    :ok = Approvers.revoke("alice", by: "test")
    assert %{status: 401} = call(:get, "/v1/whoami", t)
  end

  test "whoami", %{patient: _p} do
    t = token("alice", ["checkout/*=approve"])

    assert %{
             "id" => "alice",
             "roles" => [%{"scope" => "checkout/*", "role" => "approve"}],
             "kill_switch" => false
           } =
             call(:get, "/v1/whoami", t) |> json()
  end

  test "list and show only what the approver may see", %{patient: p} do
    degraded(p)
    {_t, r} = waiting(p, TestRemedies.Risky)
    {_t2, r2} = waiting(p <> "-other", TestRemedies.Risky)
    mine = token("alice", ["#{p}=deny"])

    assert %{"approvals" => [%{"id" => id, "steps" => [%{"remedy" => "risky"}]}]} =
             call(:get, "/v1/approvals", mine) |> json()

    assert id == r.id

    assert %{"total" => 1, "truncated" => false} =
             call(:get, "/v1/approvals", mine) |> json()

    assert %{"approvals" => []} = call(:get, "/v1/approvals?patient=#{p}-other", mine) |> json()
    assert %{"approvals" => [_]} = call(:get, "/v1/approvals?patient=#{p}", mine) |> json()
    assert %{status: 200} = call(:get, "/v1/approvals/#{r.id}", mine)
    assert %{status: 404} = call(:get, "/v1/approvals/#{r2.id}", mine)
    assert %{status: 404} = call(:get, "/v1/approvals/not-a-uuid", mine)

    # Nor answer it.
    assert %{status: 404} =
             call(:post, "/v1/approvals/#{r2.id}/deny", mine, %{reason: "no"})
  end

  test "approve: the steps hash is required and must match", %{patient: p} do
    degraded(p)
    {t, r} = waiting(p, TestRemedies.Risky)
    tok = token("alice")

    assert %{status: 422, resp_body: body} =
             call(:post, "/v1/approvals/#{r.id}/approve", tok, %{})

    assert body =~ "steps_hash_required"

    assert %{status: 409} =
             call(:post, "/v1/approvals/#{r.id}/approve", tok, %{
               steps_hash: String.duplicate("a", 96)
             })

    assert %{status: 200} =
             conn =
             call(:post, "/v1/approvals/#{r.id}/approve", tok, %{
               steps_hash: r.steps_hash,
               reason: "looks right"
             })

    assert %{"state" => "approved", "remaining" => 0} = json(conn)
    assert Repo.get!(Treatment, t.id).state != "awaiting_approval"

    assert %{status: 409, resp_body: again} =
             call(:post, "/v1/approvals/#{r.id}/approve", tok, %{steps_hash: r.steps_hash})

    assert again =~ "not_pending:approved"
  end

  test "with the API channel off, its answers are refused", %{patient: p} do
    degraded(p)
    {_t, r} = waiting(p, TestRemedies.Risky)
    tok = token("alice")
    approvals = Application.get_env(:healer, :approvals)
    on_exit(fn -> Application.put_env(:healer, :approvals, approvals) end)

    Application.put_env(
      :healer,
      :approvals,
      Keyword.put(approvals, :channels, [Healer.Approvals.Webhook])
    )

    for {path, body} <- [
          {"approve", %{steps_hash: r.steps_hash}},
          {"deny", %{reason: "no", steps_hash: r.steps_hash}}
        ] do
      assert %{status: 403, resp_body: b} =
               call(:post, "/v1/approvals/#{r.id}/#{path}", tok, body)

      assert b =~ "channel_off"
    end

    assert [] = Healer.Approvals.decisions(r)
  end

  test "deny needs a reason; the wrong role is refused", %{patient: p} do
    degraded(p)
    {_t, r} = waiting(p, TestRemedies.Purge, proposed_by: "alice")
    alice = token("alice")
    dan = token("dan", ["*=deny"])

    assert %{status: 403, resp_body: b} =
             call(:post, "/v1/approvals/#{r.id}/approve", alice, %{steps_hash: r.steps_hash})

    assert b =~ "self_approval"

    assert %{status: 403, resp_body: b} =
             call(:post, "/v1/approvals/#{r.id}/approve", dan, %{steps_hash: r.steps_hash})

    assert b =~ "forbidden"
    assert %{status: 422} = call(:post, "/v1/approvals/#{r.id}/deny", dan, %{})
    assert %{status: 200} = conn = call(:post, "/v1/approvals/#{r.id}/deny", dan, %{reason: "no"})
    assert %{"state" => "denied"} = json(conn)
  end

  test "partial approvals report what remains; expired requests are gone", %{patient: p} do
    degraded(p)
    {_t, r} = waiting(p, TestRemedies.Purge)
    tok = token("alice")

    assert %{"state" => "pending", "remaining" => 1} =
             call(:post, "/v1/approvals/#{r.id}/approve", tok, %{steps_hash: r.steps_hash})
             |> json()

    {_t, r2} = waiting(p, TestRemedies.Risky)
    Repo.update!(Ecto.Changeset.change(r2, expires_at: DateTime.add(DateTime.utc_now(), -1)))

    assert %{status: 410} =
             call(:post, "/v1/approvals/#{r2.id}/approve", tok, %{steps_hash: r2.steps_hash})
  end

  test "a refusal by the policy gate at the last approval", %{patient: p} do
    {_t, r} = waiting(p, TestRemedies.Risky)
    tok = token("alice")

    assert %{status: 409, resp_body: b} =
             call(:post, "/v1/approvals/#{r.id}/approve", tok, %{steps_hash: r.steps_hash})

    assert b =~ "policy:verdict_healthy"
    # A deny with no body at all still needs a reason.
    conn =
      conn(:post, "/v1/approvals/#{r.id}/deny", "")
      |> put_req_header("authorization", "Bearer " <> tok)
      |> Router.call(@opts)

    assert conn.status == 422
  end

  test "bodies are capped and must be JSON", %{patient: p} do
    degraded(p)
    {_t, r} = waiting(p, TestRemedies.Risky)
    tok = token("alice")
    big = %{reason: String.duplicate("x", 20_000)}
    assert %{status: 413} = call(:post, "/v1/approvals/#{r.id}/deny", tok, big)

    conn =
      conn(:post, "/v1/approvals/#{r.id}/deny", "{nope")
      |> put_req_header("authorization", "Bearer " <> tok)
      |> Router.call(@opts)

    assert conn.status == 400
    assert %{status: 400} = call(:post, "/v1/approvals/#{r.id}/deny", tok, [1, 2])
  end

  test "rate limits per token and per address" do
    Application.put_env(:healer, :approvals_api,
      rate_limit: [
        per_address_per_second: 0.001,
        per_address_burst: 100,
        per_token_per_second: 0.001,
        per_token_burst: 2
      ]
    )

    tok = token("alice")
    assert %{status: 200} = call(:get, "/v1/whoami", tok)
    assert %{status: 200} = call(:get, "/v1/whoami", tok)
    assert %{status: 429} = call(:get, "/v1/whoami", tok)

    Application.put_env(:healer, :approvals_api,
      rate_limit: [per_address_per_second: 0.001, per_address_burst: 1]
    )

    Throttle.reset()
    assert %{status: 401} = call(:get, "/v1/whoami", nil)
    assert %{status: 429} = call(:get, "/v1/whoami", nil)
  end

  test "an IPv6 client counts by its /64: new addresses there get no new buckets" do
    Application.put_env(:healer, :approvals_api,
      rate_limit: [per_address_per_second: 0.001, per_address_burst: 12]
    )

    from = fn n, token ->
      conn(:get, "/v1/whoami")
      |> Map.put(:remote_ip, {0x2001, 0xDB8, 1, 2, 0, 0, 0, n})
      |> then(&if(token, do: put_req_header(&1, "authorization", "Bearer " <> token), else: &1))
      |> Router.call(@opts)
    end

    # Ten wrong tokens, each from another address of the /64: locked out.
    for n <- 1..10, do: assert(%{status: 401} = from.(n, "wrong"))
    assert %{status: 429, resp_body: "too many failed attempts"} = from.(11, "wrong")

    # And the address bucket is the /64's too.
    assert %{status: 429} = from.(12, nil)
    assert %{status: 429, resp_body: "too many requests"} = from.(13, nil)

    # Another /64 has its own.
    conn =
      conn(:get, "/v1/whoami")
      |> Map.put(:remote_ip, {0x2001, 0xDB8, 1, 3, 0, 0, 0, 1})
      |> Router.call(@opts)

    assert conn.status == 401
  end

  test "clients without a credential can't lock approvers on the same address out" do
    Application.put_env(:healer, :approvals_api,
      rate_limit: [per_address_per_second: 0.001, per_address_burst: 3]
    )

    boss = token("boss", ["*=kill_switch"])
    unknown = "heals_" <> String.duplicate("0", 24) <> "_" <> String.duplicate("A", 43)

    # Requests with no token, or a token naming no credential, drain the
    # address's bucket...
    for _ <- 1..3, do: call(:get, "/nope", nil)
    assert %{status: 429} = call(:get, "/nope", nil)
    assert %{status: 429} = call(:get, "/v1/whoami", unknown)

    # ...but the approver's own token still gets through, within its bucket.
    assert %{status: 200} = call(:post, "/v1/kill-switch", boss, %{on: true})
    assert Application.fetch_env!(:healer, :healing)[:kill_switch]
    assert %{status: 200} = call(:get, "/v1/whoami", boss)
  end

  test "past the address's limit, made-up token ids cost no lookup each and lock no approver out" do
    Application.put_env(:healer, :approvals_api,
      rate_limit: [per_address_per_second: 0.001, per_address_burst: 1]
    )

    alice = token("alice")
    test = self()
    handler = "lookups-#{inspect(test)}"

    :telemetry.attach(
      handler,
      [:healer, :repo, :query],
      fn _event, _measure, meta, _ ->
        if meta.source == "approver_credentials", do: send(test, :lookup)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    call(:get, "/nope", nil)

    for n <- 1..20 do
      id = n |> Integer.to_string(16) |> String.pad_leading(24, "0") |> String.downcase()
      made_up = "heals_#{id}_" <> String.duplicate("A", 43)
      assert %{status: 429} = call(:get, "/v1/whoami", made_up)
    end

    lookups = fn ->
      Stream.repeatedly(fn -> receive(do: (:lookup -> 1), after: (0 -> nil)) end)
    end

    # At most one reload of the active ids a second, whatever the ids.
    assert lookups.() |> Enum.take_while(& &1) |> length() <= 1

    # Alice, not seen signing in since the start, still gets through.
    assert %{status: 200} = call(:get, "/v1/whoami", alice)
  end

  test "a token issued by another node is found by a reload within a second" do
    Application.put_env(:healer, :approvals_api,
      rate_limit: [per_address_per_second: 0.001, per_address_burst: 1]
    )

    alice = token("alice")
    {:ok, cred} = Approvers.token_id(alice)
    call(:get, "/nope", nil)

    # As if issued by another node (mix healer.approvers) just after the
    # last reload: not in this node's set yet...
    forget = fn loaded_ago ->
      :sys.replace_state(Healer.Approvals.ActiveTokens, fn s ->
        :ets.delete(Healer.Approvals.ActiveTokens, cred)
        %{s | loaded: System.monotonic_time(:millisecond) - loaded_ago}
      end)
    end

    forget.(0)
    assert %{status: 429} = call(:get, "/v1/whoami", alice)

    # ...and found by the next reload, a second after the last.
    forget.(1_000)
    assert %{status: 200} = call(:get, "/v1/whoami", alice)
  end

  test "names a sender invents in ingest don't push out the buckets of approvers who signed in" do
    Application.put_env(:healer, :approvals_api,
      rate_limit: [per_address_per_second: 0.001, per_address_burst: 1]
    )

    alice = token("alice")
    assert %{status: 200} = call(:get, "/v1/whoami", alice)

    # Ingest's buckets for 10,000 invented patients fill its table...
    for i <- 1..10_001,
        do: Throttle.take({:signals, "ingest:x", "p#{i}"}, 1, 1, 1)

    # ...and a flood from the shared address drains its buckets...
    made_up = "heals_" <> String.duplicate("0", 24) <> "_" <> String.duplicate("A", 43)
    for _ <- 1..3, do: call(:get, "/v1/whoami", made_up)

    # ...but alice still gets through.
    assert %{status: 200} = call(:get, "/v1/whoami", alice)
  end

  test "freezes: seen by the patient's people, lifted only by lift_freeze, with a reason" do
    now = DateTime.utc_now()

    Repo.insert_all(Security.Freeze, [
      %{patient: "shop/a", frozen_at: now},
      %{patient: "other", frozen_at: now}
    ])

    viewer = token("viewer", ["shop/*=deny"])
    lifter = token("lifter", ["shop/*=lift_freeze"])
    approver = token("approver", ["shop/*=approve"])

    assert %{"freezes" => [%{"patient" => "shop/a", "frozen_at" => _}]} =
             call(:get, "/v1/freezes", viewer) |> json()

    assert %{"freezes" => [%{"patient" => "shop/a"}]} =
             call(:get, "/v1/freezes", lifter) |> json()

    # Approving requests isn't lifting the freeze; another patient's freeze
    # isn't there for them at all.
    assert %{status: 403} = call(:post, "/v1/freezes/shop%2Fa/lift", approver, %{reason: "x"})
    assert %{status: 404} = call(:post, "/v1/freezes/other/lift", lifter, %{reason: "x"})
    assert %{status: 422} = call(:post, "/v1/freezes/shop%2Fa/lift", lifter, %{})
    assert %{status: 422} = call(:post, "/v1/freezes/shop%2Fa/lift", lifter, %{reason: ""})

    assert %{status: 200} =
             conn = call(:post, "/v1/freezes/shop%2Fa/lift", lifter, %{reason: "false alarm"})

    assert %{"patient" => "shop/a", "lifted" => true} = json(conn)
    refute Security.frozen?("shop/a")
    assert Security.frozen?("other")
    assert %{status: 404} = call(:post, "/v1/freezes/shop%2Fa/lift", lifter, %{reason: "again"})
    assert %{"freezes" => []} = call(:get, "/v1/freezes", lifter) |> json()

    [entry] =
      Repo.all(
        from e in IntentEntry,
          where:
            e.event == "security_freeze_lifted" and fragment("?->>'patient'", e.data) == "shop/a"
      )

    assert entry.data == %{"patient" => "shop/a", "by" => "lifter", "reason" => "false alarm"}
  end

  test "the kill switch needs its role" do
    tok = token("alice")
    assert %{status: 403} = call(:post, "/v1/kill-switch", tok, %{on: true})
    boss = token("boss", ["*=kill_switch"])
    assert %{status: 400} = call(:post, "/v1/kill-switch", boss, %{on: "yes"})
    assert %{status: 200} = call(:post, "/v1/kill-switch", boss, %{on: true})
    assert Application.fetch_env!(:healer, :healing)[:kill_switch]
    assert %{"kill_switch" => true} = call(:get, "/v1/whoami", boss) |> json()
    assert %{status: 200} = call(:post, "/v1/kill-switch", boss, %{on: false})
    refute Application.fetch_env!(:healer, :healing)[:kill_switch]

    assert %{status: 413} =
             call(:post, "/v1/kill-switch", boss, %{on: String.duplicate("x", 20_000)})
  end

  test "answers through the API and IEx share the rules", %{patient: p} do
    degraded(p)
    {t, r} = waiting(p, TestRemedies.Purge)
    tok = token("alice")
    approver!("bob")

    assert %{"remaining" => 1} =
             call(:post, "/v1/approvals/#{r.id}/approve", tok, %{steps_hash: r.steps_hash})
             |> json()

    assert {:error, :already_decided} = Healing.approve(t.id, by: "alice")
    assert :ok = Healing.approve(t.id, by: "bob")
  end

  # A test adapter whose body arrives only after `meanwhile` has run: the
  # stand-in for a client that sends its body slowly while the approver is
  # revoked or changed.
  defmodule LateBody do
    @moduledoc false
    @behaviour Plug.Conn.Adapter
    alias Plug.Adapters.Test.Conn, as: T

    def read_req_body(payload, opts) do
      case Process.delete(:late_body) do
        nil -> :ok
        fun -> fun.()
      end

      T.read_req_body(payload, opts)
    end

    defdelegate send_resp(p, s, h, b), to: T
    defdelegate send_file(p, s, h, f, o, l), to: T
    defdelegate send_chunked(p, s, h), to: T
    defdelegate chunk(p, b), to: T
    defdelegate inform(p, s, h), to: T
    defdelegate upgrade(p, u, o), to: T
    defdelegate push(p, path, h), to: T
    defdelegate get_peer_data(p), to: T
    defdelegate get_http_protocol(p), to: T
    defdelegate get_sock_data(p), to: T
    defdelegate get_ssl_data(p), to: T
  end

  defp late_call(path, token, body, meanwhile) do
    conn =
      conn(:post, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)

    Process.put(:late_body, meanwhile)
    Router.call(%{conn | adapter: {LateBody, elem(conn.adapter, 1)}}, @opts)
  end

  describe "an approver changed while the body is on its way" do
    test "a revoked or disabled approver's approval doesn't count", %{patient: p} do
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)
      path = "/v1/approvals/#{r.id}/approve"

      for change <- [
            fn -> Approvers.revoke("alice", by: "test") end,
            fn -> Approvers.disable("alice", by: "test") end,
            fn -> approver!("alice", ["*=deny"]) end
          ] do
        tok = token("alice")

        assert %{status: 403, resp_body: b} =
                 late_call(path, tok, %{steps_hash: r.steps_hash}, change)

        assert b =~ "forbidden"
        assert Repo.get!(Treatment, t.id).state == "awaiting_approval"
      end

      # Unchanged, the same late body counts.
      approver!("alice")
      {:ok, tok} = Approvers.issue_token("alice", by: "test")

      assert %{status: 200} =
               late_call(path, tok, %{steps_hash: r.steps_hash}, fn -> :ok end)
    end

    test "a token revoked by a new one no longer approves", %{patient: p} do
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)
      tok = token("alice")

      assert %{status: 403} =
               late_call("/v1/approvals/#{r.id}/approve", tok, %{steps_hash: r.steps_hash}, fn ->
                 Approvers.issue_token("alice", by: "test")
               end)

      assert Repo.get!(Treatment, t.id).state == "awaiting_approval"
    end

    test "the kill switch is not changed by a revoked approver" do
      boss = token("boss", ["*=kill_switch"])

      assert %{status: 403} =
               late_call("/v1/kill-switch", boss, %{on: true}, fn ->
                 Approvers.revoke("boss", by: "test")
               end)

      refute Application.fetch_env!(:healer, :healing)[:kill_switch]
    end
  end

  test "a body that arrives past the request's deadline is refused" do
    boss = token("boss", ["*=kill_switch"])

    late =
      conn(:post, "/v1/kill-switch", Jason.encode!(%{on: true}))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> boss)
      |> put_private(:heals_deadline, System.monotonic_time(:millisecond) - 1)

    assert %{status: 408} = Router.call(late, @opts)
    refute Application.fetch_env!(:healer, :healing)[:kill_switch]

    Application.put_env(:healer, :approvals_api, request_timeout_ms: 1)

    assert %{status: 408} =
             late_call("/v1/kill-switch", boss, %{on: true}, fn -> Process.sleep(5) end)

    refute Application.fetch_env!(:healer, :healing)[:kill_switch]
  end

  describe "transport" do
    test "plaintext only on loopback; TLS anywhere" do
      assert {:ok, opts} = Transport.bandit_opts(ip: {127, 0, 0, 1}, port: 1)
      assert opts[:plug] == Router
      assert {:error, msg} = Transport.bandit_opts(ip: {0, 0, 0, 0}, port: 1)
      assert msg =~ "loopback"

      assert {:ok, tls} =
               Transport.bandit_opts(
                 ip: {0, 0, 0, 0},
                 port: 1,
                 tls: [certfile: "c", keyfile: "k"]
               )

      assert tls[:scheme] == :https
      assert tls[:thousand_island_options][:transport_options][:versions] == [:"tlsv1.3"]

      # A real bound on connections, divided among the acceptors.
      for o <- [opts, tls] do
        ti = o[:thousand_island_options]
        assert ti[:num_acceptors] * ti[:num_connections] <= 1_024
        assert ti[:read_timeout] == 15_000
      end
    end
  end

  test "the API channel verifies a token itself when not given an approver" do
    tok = token("alice")
    alias Healer.Approvals.Channel.API

    assert {:ok, %{approver: %{id: "alice"}, channel: "api", relayed: false}} =
             API.verify(%{bearer: tok, request_id: "x", decision: :approve})

    assert {:error, :unauthorized} =
             API.verify(%{bearer: "nope", request_id: "x", decision: :deny})

    assert {:error, :invalid} = API.verify(%{decision: :maybe})
    assert %{name: "api", answers: true} = API.describe()
    assert :ok = API.deliver(:requested, %{})

    alias Healer.Approvals.Channel.IEx
    assert %{name: "iex"} = IEx.describe()
    assert :ok = IEx.deliver(:updated, %{})
    assert {:error, :invalid} = IEx.verify(%{})
  end
end
