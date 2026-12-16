defmodule Healer.Approvals.ChatWebhookTest do
  @moduledoc """
  Chat webhooks (`format: "chat"`): a readable message when a request is
  made and when it ends, freeze and lift notices on every webhook, and
  outside text that can't mention or link.
  """
  use Healer.DataCase, async: false

  import Healer.ApprovalFixtures

  alias Healer.Approvals.Webhook
  alias Healer.Approvals.Webhook.{Chat, Sender}
  alias Healer.Healing.Security
  alias Healer.Ingest.Throttle
  alias Healer.TestRemedies

  @moduletag :capture_log
  @port 17_496
  @secret String.duplicate("s", 32)

  defmodule Receiver do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      test = :persistent_term.get({__MODULE__, :test}, nil)
      if test, do: send(test, {:delivery, conn.request_path, conn.req_headers, body})
      send_resp(conn, 200, "ok")
    end
  end

  setup do
    Throttle.reset()
    approvals = Application.get_env(:healer, :approvals)
    healing = Application.fetch_env!(:healer, :healing)

    Application.put_env(
      :healer,
      :approvals,
      Keyword.merge(approvals,
        webhooks: [
          %{id: "chat", format: "chat", url: "http://127.0.0.1:#{@port}/chat"},
          %{id: "signed", url: "http://127.0.0.1:#{@port}/signed", secret: @secret}
        ],
        webhook_delivery: [base_ms: 10, max_ms: 20, max_attempts: 2, timeout_ms: 2_000]
      )
    )

    :ok = Webhook.load()
    :persistent_term.put({Receiver, :test}, self())
    start_supervised!({Bandit, plug: Receiver, ip: {127, 0, 0, 1}, port: @port})

    on_exit(fn ->
      eventually(fn -> Sender.size() == 0 end, 5_000)
      Application.put_env(:healer, :approvals, approvals)
      Application.put_env(:healer, :healing, healing)
      :persistent_term.erase({Webhook, :webhooks})
      :persistent_term.erase({Receiver, :test})
      Throttle.reset()
    end)

    :ok
  end

  defp next(path) do
    assert_receive {:delivery, ^path, headers, body}, 2_000
    {headers, Jason.decode!(body)}
  end

  test "config: a chat webhook has no secrets; a format is one of two" do
    ok = %{id: "c", format: "chat", url: "https://hooks.example/x"}
    assert {:ok, [%{secret: nil, callback_secret: nil, patients: ["*"]}]} = Webhook.validate([ok])

    assert {:error, msg} = Webhook.validate([Map.put(ok, :secret, @secret)])
    assert msg =~ "no secret"
    assert {:error, msg} = Webhook.validate([Map.put(ok, :callback_secret, @secret)])
    assert msg =~ "no secret"
    assert {:error, msg} = Webhook.validate([%{ok | format: "teams"}])
    assert msg =~ "format"
    assert {:error, _} = Webhook.validate([%{ok | url: "http://hooks.example/x"}])

    assert {:ok, [%{format: "heals"}]} =
             Webhook.validate([%{id: "h", url: "https://h.example/x", secret: @secret}])
  end

  test "a request: one message when made, one when it ends; unsigned", %{patient: p} do
    approver!("alice")
    degraded(p)
    {t, r} = waiting(p, TestRemedies.Risky, runbook: "shop/rollback")

    {headers, %{"text" => text} = body} = next("/chat")
    assert Map.keys(body) == ["text"]
    refute List.keymember?(headers, "heals-signature", 0)
    assert text =~ "approval needed* for `#{p}`: 1 approval"
    assert text =~ "`heals approve #{r.id}`"
    assert text =~ "heals deny #{r.id}"
    assert text =~ "Steps:\n1. `"
    assert text =~ "Answer before "

    # The signed webhook gets heals' own event, as before.
    {headers, %{"type" => "dev.heals.approval.requested"}} = next("/signed")
    assert List.keymember?(headers, "heals-signature", 0)

    :ok = Healer.Healing.approve(t.id, by: "alice")
    {_, %{"text" => done}} = next("/chat")
    assert done =~ "request for `#{p}` (`shop/rollback`) *approved* by `alice`."
    {_, %{"type" => "dev.heals.approval.updated"}} = next("/signed")
  end

  test "a freeze and its lift reach every webhook", %{patient: p} do
    Application.put_env(
      :healer,
      :healing,
      Keyword.merge(Application.fetch_env!(:healer, :healing),
        security_signals: [%{sender: "ingest:falco"}]
      )
    )

    {:ok, id} =
      Healer.Triage.ingest(
        signal(p, %{kind: :log, source: "falco <!channel>", subject: "pod/`x`"}),
        "ingest:falco"
      )

    incident = Repo.get!(Healer.Incidents.Incident, id)
    assert Security.freeze(incident)

    {_, %{"text" => text}} = next("/chat")
    assert text =~ "`#{p}` is *frozen*"
    assert text =~ "from `falco &lt;!channel&gt;` about `pod/'x'`"
    assert text =~ "`heals lift #{p} --reason"
    refute text =~ "<!channel>"

    {_, %{"type" => "dev.heals.patient.frozen", "patient" => ^p, "incident" => i}} =
      next("/signed")

    assert i["id"] == id and i["source"] == "falco <!channel>"

    # Frozen already: no second notice.
    assert Security.freeze(incident)
    refute_receive {:delivery, _, _, _}, 300

    :ok = Security.lift(p, by: "bob", reason: "a drill")
    {_, %{"text" => lifted}} = next("/chat")
    assert lifted =~ "`#{p}`'s security freeze was lifted by `bob`: `a drill`."

    {_, %{"type" => "dev.heals.patient.lifted", "by" => "bob", "reason" => "a drill"}} =
      next("/signed")
  end

  test "a grant's life reaches the webhooks: made, a heal, narrowed, ended", %{patient: p} do
    alias Healer.Grants

    {:ok, g} =
      Grants.create(
        %{
          "patients" => [p, "#{p}-b"],
          "remedies" => ["risky"],
          "max_level" => 3,
          "until" => DateTime.add(DateTime.utc_now(), 3600),
          "max_heals" => 5,
          "reason" => "weekend"
        },
        approver!("alice")
      )

    {_, %{"text" => made}} = next("/chat")
    assert made =~ "`alice` granted heals to act without asking for `#{p}`, `#{p}-b`"
    assert made =~ "at most 5 heals"
    assert made =~ "heals grant revoke #{g.id}"

    {_, %{"type" => "dev.heals.grant.granted", "grant" => %{"id" => id}}} = next("/signed")
    assert id == g.id

    Grants.finished(%Healer.Healing.Treatment{grant_id: g.id, state: "kept", patient: p})
    {_, %{"text" => heal}} = next("/chat")
    assert heal =~ "acted on `#{p}` under grant `#{g.id}`"
    {_, %{"type" => "dev.heals.grant.heal", "outcome" => "kept"}} = next("/signed")

    Grants.finished(%Healer.Healing.Treatment{grant_id: g.id, state: "rolled_back", patient: p})
    texts = for _ <- 1..2, do: next("/chat") |> elem(1) |> Map.fetch!("text")
    assert Enum.any?(texts, &(&1 =~ "no longer covers `#{p}`: `treatment_rolled_back`"))
    types = for _ <- 1..2, do: next("/signed") |> elem(1) |> Map.fetch!("type")
    assert "dev.heals.grant.narrowed" in types

    {:ok, _} = Grants.revoke(g.id, %{id: "alice"}, "done")
    {_, %{"text" => ended}} = next("/chat")
    assert ended =~ "ended (`revoked by alice: done`) after 0 heals. People are asked again."
    {_, %{"type" => "dev.heals.grant.ended"}} = next("/signed")
  end

  test "every way a request ends, and what a message leaves out when it isn't known" do
    base = %{"id" => "r1", "patient" => "shop", "proposer" => %{"runbook" => "shop/rb"}}
    ended = &Chat.request(:updated, Map.merge(base, &1))

    assert ended.(%{
             "state" => "denied",
             "decisions" => [%{"decision" => "deny", "approver" => "bob"}]
           }) =~
             "(`shop/rb`) *denied* by `bob`."

    assert ended.(%{"state" => "approved", "decisions" => []}) =~ "*approved* by someone."
    assert ended.(%{"state" => "expired"}) =~ "*expired*: nobody approved in time."
    assert ended.(%{"state" => "void"}) =~ "is *void*"
    assert ended.(%{"state" => "odd<x>"}) =~ "is now `odd&lt;x&gt;`."
    refute Chat.request(:updated, %{"id" => "r", "patient" => "p", "state" => "void"}) =~ "(`"

    made =
      Chat.request(:requested, %{
        "id" => "r2",
        "patient" => nil,
        "expires_at" => "2026-12-16T10:00:00Z",
        "incident" => %{"kind" => "crash", "source" => "deployment/api", "subject" => ""},
        "steps" => [
          %{"remedy" => "a", "params" => "x", "reversibility" => "forward_only", "level" => 3},
          %{"remedy" => "b", "params" => %{}, "reversibility" => "partial"},
          %{"remedy" => "c"}
        ]
      })

    assert made =~ "for `-`: approval"
    assert made =~ "Incident: `crash` from `deployment/api`\n"
    assert made =~ "1. `a` `{}` (forward-only, level 3)"
    assert made =~ "2. `b` `{}` (partial)"
    assert made =~ "3. `c` `{}` (reversibility unknown)"
    assert made =~ "10:00 UTC on 16 Dec"

    bare = Chat.request(:requested, %{"id" => "r3", "patient" => "p", "expires_at" => "soon"})
    refute bare =~ "Incident:" or bare =~ "Steps:"
    assert bare =~ "Answer before it expires"
    assert Chat.request(:requested, %{"id" => "r4", "patient" => "p"}) =~ "before it expires"

    assert Chat.notice(:lifted, %{patient: "p", by: "bob"}) ==
             "heals: `p`'s security freeze was lifted by `bob`. " <>
               "Its treatments may run without people again."

    huge =
      Chat.request(:requested, %{
        "id" => "r5",
        "patient" => "p",
        "reason" => nil,
        "steps" =>
          for(
            n <- 1..8,
            do: %{
              "remedy" => String.duplicate("r", 150) <> "#{n}",
              "params" => %{"k" => String.duplicate("v", 150)}
            }
          )
      })

    assert byte_size(huge) <= 3_500 and String.valid?(huge)
  end

  test "outside text is quoted: no mentions, links or breaking out; bounded" do
    hostile = "<!channel> <@U123> <https://evil.example|click> `code` &amp;\n@here"

    text =
      Chat.request(:requested, %{
        "id" => "r1",
        "patient" => "shop",
        "required" => 2,
        "security" => true,
        "reason" => hostile,
        "incident" => %{"kind" => "vital", "source" => hostile, "subject" => hostile},
        "steps" => [%{"remedy" => "deny_egress", "params" => %{"workload" => hostile}}],
        "expires_at" => ~U[2026-12-16 10:00:00Z]
      })

    refute text =~ "<!"
    refute text =~ "<@"
    refute text =~ "<https"
    assert text =~ "&lt;!channel&gt;"
    assert text =~ "&amp;amp;"
    assert text =~ "2 approvals, from different people"
    assert text =~ "security"
    assert text =~ "10:00 UTC on 16 Dec"
    # Every backtick is ours: outside text can't open or close a quote.
    assert text =~ "'code'"
    # @here sits inside a code quote, where chat doesn't mention anyone.
    assert text =~ ~r/`[^`]*@here[^`]*`/

    long = Chat.code(String.duplicate("é", 400))
    assert byte_size(long) < 200 and String.valid?(long)

    many = for n <- 1..20, do: %{"remedy" => "r#{n}", "params" => %{}}
    text = Chat.request(:requested, %{"id" => "r", "patient" => "p", "steps" => many})
    assert text =~ "and 12 more"
  end
end
