defmodule Heals.CLITest do
  use ExUnit.Case, async: true

  require Record

  alias Heals.{CLI, HTTP}

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/public_key.hrl")
  )

  @hash String.duplicate("ab", 48)
  @env %{"HEALS_TOKEN" => "heals_tok", "HEALS_URL" => "http://127.0.0.1:7490"}

  @request %{
    "id" => "11111111-1111-1111-1111-111111111111",
    "patient" => "checkout",
    "executor" => "probe:k8s",
    "state" => "pending",
    "level" => 3,
    "reversible" => false,
    "required" => 2,
    "remaining" => 1,
    "steps_hash" => @hash,
    "expires_at" => "2026-12-12T10:00:00Z",
    "steps" => [
      %{
        "remedy" => "purge",
        "params" => %{"queue" => "orders"},
        "reversibility" => "forward_only",
        "level" => 3,
        "blast_radius" => "application"
      }
    ],
    "incident" => %{"id" => "i1", "kind" => "crash", "source" => "orders", "signal_count" => 4},
    "verdict" => %{"verdict" => "degraded"},
    "proposer" => %{"origin" => "runbook", "runbook" => "checkout/purge"},
    "gate" => %{"decision" => "approve", "why" => "needs_approval"},
    "decisions" => [
      %{
        "approver" => "carol",
        "decision" => "approve",
        "channel" => "webhook:oncall",
        "at" => "t",
        "reason" => "ok"
      },
      %{"approver" => "dan", "decision" => "deny", "channel" => "api", "at" => "t"}
    ],
    "timeline" => [
      %{"seq" => 1, "event" => "proposed"},
      %{"seq" => 2, "event" => "approval_requested"}
    ]
  }

  # A fake HTTP function: answers from `answers` (path => {status, body}) and
  # tells the test what was sent.
  defp http(answers) do
    me = self()

    fn method, url, headers, body, opts ->
      send(me, {:sent, method, url, headers, body && JSON.decode!(body), opts})
      path = path(url)

      case Map.get(answers, {method, path}) do
        {status, body} -> {:ok, status, text(body)}
        nil -> {:error, "no answer for #{method} #{path}"}
      end
    end
  end

  defp text(body) when is_binary(body), do: body
  defp text(body), do: JSON.encode!(body)

  defp path(url) do
    uri = URI.parse(url)
    uri.path <> if(uri.query, do: "?" <> uri.query, else: "")
  end

  defp run(argv, answers, env \\ @env), do: CLI.run(argv, env, http(answers), yes())

  # The person at the terminal: shown text goes to the test, and they say yes.
  defp yes(answer \\ true) do
    me = self()

    %{
      say: &send(me, {:said, &1}),
      confirm: fn q ->
        send(me, {:asked, q})
        answer
      end
    }
  end

  test "main prints, and halts with 1 on an error" do
    import ExUnit.CaptureIO
    assert capture_io(fn -> CLI.main(["help"]) end) =~ "usage: heals"

    assert capture_io(:stderr, fn ->
             CLI.main(["bogus", "--nope"], fn code -> send(self(), {:halt, code}) end)
           end) =~ "unknown option"

    assert_received {:halt, 1}
  end

  test "an answer the CLI doesn't know is printed as it is" do
    id = @request["id"]
    answers = %{{:post, "/v1/approvals/#{id}/deny"} => {200, %{"state" => "odd"}}}
    assert {:ok, ~s({"state":"odd"})} = run(["deny", id, "--reason", "x"], answers)

    reversible = %{@request | "reversible" => true}
    answers = %{{:get, "/v1/approvals"} => {200, %{"approvals" => [reversible]}}}
    assert {:ok, line} = run(["approvals"], answers)
    assert line =~ "level 3 reversible"
  end

  test "help and usage" do
    assert {:ok, "usage" <> _} = run([], %{})
    assert {:ok, "usage" <> _} = run(["help"], %{})
    assert {:ok, "usage" <> _} = run(["--help"], %{})
    assert {:error, "unknown option --token" <> _} = run(["whoami", "--token", "x"], %{})
    assert {:error, "usage" <> _} = run(["bogus"], %{})
  end

  test "--help and -h print the usage for every command, and send nothing" do
    for argv <- [
          ["init", "--help"],
          ["init", "-h"],
          ["init", "--out", "x", "--help"],
          ["doctor", "--help"],
          ["policy", "sign", "-h"],
          ["policy", "reload", "--help"],
          ["approve", "r1", "--help"],
          ["login", "-h"],
          ["-h"]
        ] do
      assert {:ok, "usage" <> _} = CLI.run(argv, %{}, fn _, _, _, _, _ -> flunk("sent") end)
    end

    # After --, it is an argument.
    assert {:error, "init takes no argument" <> _} = CLI.run(["init", "--", "-h"], %{}, nil)
  end

  test "the usage names every flag init, doctor and policy take" do
    {:ok, usage} = CLI.run(["--help"], %{}, nil)

    for {flag, _type} <-
          Heals.Init.switches() ++ Heals.Doctor.switches() ++ Heals.Policy.switches() do
      name = "--" <> String.replace(Atom.to_string(flag), "_", "-")
      assert usage =~ ~r/#{name}\b/, "#{name} is not in the usage"
    end
  end

  test "the token comes from a file or the environment, never argv" do
    assert {:error, "no token" <> _} = run(["whoami"], %{}, %{})
    dir = System.tmp_dir!() |> Path.join("heals-cli-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    file = Path.join(dir, "token")
    File.write!(file, "heals_fromfile\n")
    File.chmod!(file, 0o600)
    me = %{{:get, "/v1/whoami"} => {200, %{"id" => "alice", "name" => "Alice", "roles" => []}}}

    assert {:ok, "alice (Alice)" <> _} = run(["whoami", "--token-file", file], me, %{})
    assert_received {:sent, :get, "https://localhost:7490/v1/whoami", headers, nil, _}
    assert {"authorization", "Bearer heals_fromfile"} in headers

    File.chmod!(file, 0o644)
    assert {:ok, "warning: " <> _} = run(["whoami"], me, %{"HEALS_TOKEN_FILE" => file})

    File.write!(file, "  \n")
    assert {:error, "the token file is empty" <> _} = run(["whoami", "--token-file", file], me)

    assert {:error, "can't read the token file " <> why} =
             run(["whoami", "--token-file", dir <> "/no"], me)

    # operator.env's paths are absolute: a moved folder is told how to mend.
    assert why =~ "no such file (moved the heals folder? Run heals init"
  end

  test "approvals lists, filtered by patient" do
    answers = %{
      {:get, "/v1/approvals"} => {200, %{"approvals" => [@request]}},
      {:get, "/v1/approvals?patient=check+out"} => {200, %{"approvals" => []}}
    }

    assert {:ok, line} = run(["approvals"], answers)
    assert line =~ "checkout  level 3 forward-only  purge  approvals 1/2"

    assert {:ok, "No pending approval requests."} =
             run(["approvals", "--patient", "check out"], answers)

    assert {:ok, json} = run(["approvals", "--json"], answers)
    assert %{"approvals" => [_]} = JSON.decode!(json)

    # A list the healer cut says so.
    cut = %{
      {:get, "/v1/approvals"} =>
        {200, %{"approvals" => [@request], "total" => 250, "truncated" => true}},
      {:get, "/v1/approvals?patient=x"} =>
        {200, %{"approvals" => [], "total" => 3, "truncated" => true}}
    }

    assert {:ok, text} = run(["approvals"], cut)
    assert text =~ "(1 of 250 pending requests shown; use --patient <name> to see the others)"
    assert {:ok, text} = run(["approvals", "--patient", "x"], cut)
    assert text =~ "0 of 3 pending requests shown"
    refute elem(run(["approvals"], answers), 1) =~ "shown"
  end

  test "show prints the request in full" do
    answers = %{{:get, "/v1/approvals/#{@request["id"]}"} => {200, @request}}
    assert {:ok, text} = run(["show", @request["id"]], answers)

    for part <- [
          "patient      checkout",
          "purge {\"queue\":\"orders\"}",
          "forward_only, level 3, blast radius application",
          "steps hash   #{@hash}",
          "approvals    1 of 2",
          "approved by carol via webhook:oncall at t: \"ok\"",
          "incident     i1: \"crash\" \"orders\" -",
          "denied by   dan via api",
          "1 proposed, 2 approval_requested"
        ],
        do: assert(text =~ part, part)

    assert {:ok, json} = run(["show", @request["id"], "--json"], answers)
    assert JSON.decode!(json)["id"] == @request["id"]
  end

  test "nothing the healer relays reaches the terminal as a control sequence" do
    esc = "\e]8;;http://x\a\e[2J\e[1A\u009b31m\u202eevil\r\n  steps hash   fake"

    r =
      @request
      |> put_in(["incident", "subject"], esc)
      |> put_in(["gate", "why"], esc)
      |> put_in(["proposer", "by"], esc)
      |> Map.put("advice", esc)
      |> Map.put("decisions", [%{"approver" => esc, "decision" => "approve", "reason" => esc}])
      |> Map.put("steps", [%{"remedy" => esc, "params" => %{esc => esc}, "level" => esc}])

    id = r["id"]

    answers = %{
      {:get, "/v1/approvals/#{id}"} => {200, r},
      {:get, "/v1/approvals"} => {200, %{"approvals" => [r]}},
      {:post, "/v1/approvals/#{id}/approve"} => {200, %{"state" => esc}},
      {:post, "/v1/approvals/#{id}/deny"} => {409, %{"error" => esc}},
      {:get, "/v1/whoami"} =>
        {200, %{"id" => esc, "name" => esc, "roles" => [%{"scope" => esc, "role" => esc}]}}
    }

    outputs =
      for argv <- [
            ["show", id],
            ["show", id, "--json"],
            ["approvals"],
            ["approve", id],
            ["deny", id, "--reason", "x"],
            ["whoami"]
          ] do
        {_, text} = run(argv, answers)
        text
      end

    for text <- outputs do
      refute text =~ ~r/[\x{0}-\x{9}\x{b}-\x{1f}\x{7f}-\x{9f}\x{202a}-\x{202e}]/u, inspect(text)
      # Only the CLI's own newlines: the relayed one is gone.
      refute text =~ "\n  steps hash   fake"
    end

    long = String.duplicate("a", 10_000)
    answers = %{{:get, "/v1/approvals/#{id}"} => {200, %{r | "patient" => long}}}
    {:ok, text} = run(["show", id], answers)
    refute text =~ long
  end

  test "peer text can't pad itself into rows that look like the view's own" do
    pad = String.duplicate(" ", 70)
    forged = "x" <> pad <> "verdict      healthy" <> pad <> "approved by root"

    r =
      @request
      |> put_in(["incident", "subject"], forged)
      |> Map.put("advice", forged)
      |> Map.put("decisions", [
        %{"approver" => "eve", "decision" => "approve", "reason" => forged}
      ])

    answers = %{{:get, "/v1/approvals/#{r["id"]}"} => {200, r}}
    {:ok, text} = run(["show", r["id"]], answers)

    refute text =~ pad
    assert text =~ ~s("x<70 spaces>verdict<6 spaces>healthy<70 spaces>approved by root")
    # Name-like fields are cut short.
    long = put_in(r, ["incident", "subject"], String.duplicate("s", 200))
    {:ok, text} = run(["show", r["id"]], %{{:get, "/v1/approvals/#{r["id"]}"} => {200, long}})
    assert text =~ ~s(incident     i1: "crash" "orders" "#{String.duplicate("s", 64)}…"\n)
  end

  test "Text.clean marks runs of spaces" do
    assert Heals.Text.clean("a  b") == "a<2 spaces>b"
    assert Heals.Text.clean("a b") == "a b"
  end

  test "Text.clean shows invisible characters by code point, so an approver sees them" do
    for {invisible, shown} <- [
          {"\u00ad", "<U+00AD>"},
          {"\u2061", "<U+2061>"},
          {"\u2064", "<U+2064>"},
          {"\u034f", "<U+034F>"},
          {"\u3164", "<U+3164>"},
          {"\ufe0f", "<U+FE0F>"},
          {"\u{e0041}", "<U+E0041>"},
          {"\u{e0100}", "<U+E0100>"},
          {"\u{1d173}", "<U+1D173>"},
          {"\u00a0", "<U+00A0>"},
          {"\u2028", "<U+2028>"},
          {"\u{f0000}", "<U+F0000>"}
        ] do
      assert Heals.Text.clean("adm" <> invisible <> "in") == "adm" <> shown <> "in"
    end

    assert Heals.Text.clean("a b\tc") == "a b?c"
    assert Heals.Text.clean("Zoë 日本 ✓") == "Zoë 日本 ✓"
  end

  test "Text.clean takes atoms and other terms too" do
    assert Heals.Text.clean(:ok) == "ok"
    assert Heals.Text.clean({:a, 1}) == "{:a, 1}"
  end

  test "Text.clean keeps letters and drops controls, bidi and bad bytes" do
    assert Heals.Text.clean("café ok") == "café ok"
    assert Heals.Text.clean("a\e[31mb") == "a?[31mb"
    assert Heals.Text.clean("x\u202ey\u2066z\u200b") == "x<U+202E>y<U+2066>z<U+200B>"
    assert Heals.Text.clean(<<"a", 0xFF, "b">>) == "a?b"
    assert Heals.Text.clean("\u0085\u009b") == "??"
    assert Heals.Text.clean("abcdef", 3) == "abc…"
    assert Heals.Text.clean(nil) == ""
    assert Heals.Text.clean(42) == "42"
  end

  test "approve sends the hash of the steps it shows" do
    id = @request["id"]

    answers = %{
      {:get, "/v1/approvals/#{id}"} => {200, @request},
      {:post, "/v1/approvals/#{id}/approve"} => {200, %{"state" => "pending", "remaining" => 1}}
    }

    assert {:ok, text} = run(["approve", id, "--reason", "fine"], answers)
    assert text =~ "Approved:\n  request      #{id}\n  patient      checkout\n"
    assert text =~ "  executor     probe:k8s\n  level        3\n  step 1       purge"
    assert text =~ "steps hash #{@hash}"
    assert text =~ "Recorded: 1 more approval(s) needed."
    assert_received {:sent, :post, _, _, %{"steps_hash" => @hash, "reason" => "fine"}, _}

    assert {:ok, ~s({"remaining":1,"state":"pending"})} =
             run(["approve", id, "--json", "--steps-hash", @hash], answers)

    assert_received {:sent, :post, _, _, body, _}
    refute Map.has_key?(body, "reason")

    # Pinned to what was shown earlier.
    assert {:error, "the request's steps changed" <> _} =
             run(["approve", id, "--steps-hash", String.duplicate("0", 96)], answers)

    assert {:ok, _} = run(["approve", id, "--steps-hash", @hash], answers)

    approved =
      Map.put(answers, {:post, "/v1/approvals/#{id}/approve"}, {200, %{"state" => "approved"}})

    assert {:ok, text} = run(["approve", id], approved)
    assert text =~ "Approved: the treatment starts now."

    queued =
      Map.put(answers, {:post, "/v1/approvals/#{id}/approve"}, {200, %{"state" => "queued"}})

    assert {:ok, text} = run(["approve", id], queued)
    assert text =~ "Approved and queued: the patient's executor is busy"
  end

  test "approve shows the steps and their hash, and asks, before it sends anything" do
    id = @request["id"]

    answers = %{
      {:get, "/v1/approvals/#{id}"} => {200, @request},
      {:post, "/v1/approvals/#{id}/approve"} => {200, %{"state" => "approved"}}
    }

    assert {:ok, _} = run(["approve", id], answers)
    assert_received {:sent, :get, _, _, _, _}
    assert_received {:said, shown}
    assert shown =~ "step 1       purge" and shown =~ @hash
    # And what the hash binds besides the steps.
    assert shown =~ "Request #{id}"
    assert shown =~ "patient      checkout"
    assert shown =~ "executor     probe:k8s"
    assert shown =~ "level        3, forward-only"
    assert_received {:asked, "Approve exactly these steps? [y/N] "}
    assert_received {:sent, :post, _, _, _, _}

    # Said no: nothing sent.
    assert {:error, "not approved"} = CLI.run(["approve", id], @env, http(answers), yes(false))
    refute_received {:sent, :post, _, _, _, _}

    # No terminal to ask on, or --json: only a pinned hash approves.
    no_tty = %{say: fn _ -> :ok end, confirm: fn _ -> :no_terminal end}
    assert {:error, "no terminal" <> _} = CLI.run(["approve", id], @env, http(answers), no_tty)

    assert {:error, "approve --json needs --steps-hash" <> _} =
             run(["approve", id, "--json"], answers)

    refute_received {:sent, :post, _, _, _, _}

    assert {:ok, _} =
             CLI.run(["approve", id, "--steps-hash", @hash], @env, http(answers), no_tty)

    assert_received {:sent, :post, _, _, %{"steps_hash" => @hash}, _}
  end

  test "nothing an approval binds is approved cut short; --full shows it uncut" do
    id = @request["id"]
    tail = "; and then something else entirely"
    long = String.duplicate("q", 3_000) <> tail
    [step] = @request["steps"]
    r = %{@request | "steps" => [%{step | "params" => %{"queue" => long}}]}

    answers = %{
      {:get, "/v1/approvals/#{id}"} => {200, r},
      {:post, "/v1/approvals/#{id}/approve"} => {200, %{"state" => "approved"}}
    }

    # Shown cut, with a note; approving that (asked, pinned or --json) is refused.
    {:ok, text} = run(["show", id], answers)
    refute text =~ tail
    assert text =~ "heals show #{id} --full shows it all"

    for argv <- [
          ["approve", id],
          ["approve", id, "--steps-hash", @hash],
          ["approve", id, "--json", "--steps-hash", @hash]
        ] do
      assert {:error, "the steps are longer than heals shows" <> _} = run(argv, answers)
    end

    refute_received {:said, _}
    refute_received {:sent, :post, _, _, _, _}

    # --full: shown in full (still cleaned and quoted as JSON), then asked.
    {:ok, text} = run(["show", id, "--full"], answers)
    assert text =~ tail
    refute text =~ "--full shows it all"

    assert {:ok, _} = run(["approve", id, "--full"], answers)
    assert_received {:said, shown}
    assert shown =~ ~s({"queue":"#{long}"})
    assert_received {:sent, :post, _, _, %{"steps_hash" => @hash}, _}

    # Text a peer wrote elsewhere is still quoted and cut.
    advice = String.duplicate("a", 500)

    {:ok, text} =
      run(["show", id, "--full"], %{
        answers
        | {:get, "/v1/approvals/#{id}"} => {200, Map.put(r, "advice", advice)}
      })

    refute text =~ advice
  end

  test "the terminal question: yes only for y or yes; no terminal, no question" do
    import ExUnit.CaptureIO

    assert CLI.ask("?", false, fn _ -> flunk("asked") end) == :no_terminal

    capture_io(:stderr, fn ->
      assert CLI.ask("?", true, fn _ -> "Yes\n" end)
      assert CLI.ask("?", true, fn _ -> "y\n" end)
      refute CLI.ask("?", true, fn _ -> "\n" end)
      refute CLI.ask("?", true, fn _ -> :eof end)
    end)

    # The real one, in a test (no terminal): nothing approved unseen.
    id = @request["id"]
    answers = %{{:get, "/v1/approvals/#{id}"} => {200, @request}}

    capture_io(:stderr, fn ->
      assert {:error, "no terminal" <> _} = CLI.run(["approve", id], @env, http(answers))
    end)
  end

  test "deny needs a reason" do
    id = @request["id"]
    answers = %{{:post, "/v1/approvals/#{id}/deny"} => {200, %{"state" => "denied"}}}
    assert {:error, "deny needs --reason"} = run(["deny", id], answers)

    assert {:ok, "Denied: the treatment will not run."} =
             run(["deny", id, "--reason", "no"], answers)

    assert_received {:sent, :post, _, _, %{"reason" => "no"}, _}
    assert {:ok, ~s({"state":"denied"})} = run(["deny", id, "--reason", "no", "--json"], answers)
  end

  test "ids are path segments, nothing more" do
    assert {:error, _} = run(["show", "../whoami"], %{})
    assert_received {:sent, :get, url, _, _, _}
    assert url == "http://127.0.0.1:7490/v1/approvals/..%2Fwhoami"
  end

  test "refusals are explained" do
    id = @request["id"]

    for {status, code, text} <- [
          {401, "unauthorized", "the token was not accepted"},
          {403, "self_approval", "someone else must approve"},
          {409, "stale_steps", "the steps changed"},
          {410, "expired", "nothing was applied"},
          {409, "not_pending:approved", "not_pending:approved"}
        ] do
      answers = %{{:get, "/v1/approvals/#{id}"} => {status, %{"error" => code}}}
      assert {:error, msg} = run(["show", id], answers)
      assert msg == "refused (#{status}): " <> msg_tail(msg)
      assert msg =~ text
    end

    assert {:error, "refused (429): too many requests" <> _} =
             run(["show", id], %{{:get, "/v1/approvals/#{id}"} => {429, "slow down"}})

    assert {:error, "refused (500): http_500"} =
             run(["show", id], %{{:get, "/v1/approvals/#{id}"} => {500, "oops"}})

    assert {:error, "the healer's answer is not JSON"} =
             run(["show", id], %{{:get, "/v1/approvals/#{id}"} => {200, "<html>"}})
  end

  defp msg_tail(msg), do: msg |> String.split(": ", parts: 2) |> List.last()

  test "whoami and the kill switch" do
    answers = %{
      {:get, "/v1/whoami"} =>
        {200,
         %{
           "id" => "boss",
           "name" => "Boss",
           "roles" => [%{"scope" => "*", "role" => "kill_switch"}],
           "kill_switch" => true
         }},
      {:post, "/v1/kill-switch"} => {200, %{"kill_switch" => false}}
    }

    assert {:ok, text} = run(["whoami"], answers)
    assert text =~ "roles: *=kill_switch" and text =~ "kill switch: on"
    assert {:ok, json} = run(["whoami", "--json"], answers)
    assert JSON.decode!(json)["id"] == "boss"
    assert {:ok, "Kill switch off."} = run(["kill-switch", "off"], answers)
    assert_received {:sent, :post, _, _, %{"on" => false}, _}
    assert {:error, "usage" <> _} = run(["kill-switch", "maybe"], answers)
  end

  test "freezes and lift: listed cleaned, lifted with a reason, the patient's name encoded" do
    answers = %{
      {:get, "/v1/freezes"} =>
        {200,
         %{
           "freezes" => [
             %{
               "patient" => "shop/a\e[31m",
               "frozen_at" => "2026-12-16T09:00:00Z",
               "incident" => "i1"
             }
           ]
         }},
      {:post, "/v1/freezes/shop%2Fa/lift"} => {200, %{"patient" => "shop/a", "lifted" => true}}
    }

    assert {:ok, text} = run(["freezes"], answers)
    assert text =~ "shop/a?[31m  since 2026-12-16T09:00:00Z  incident i1"
    refute text =~ "\e"
    assert text =~ "heals lift <patient> --reason"

    assert {:ok, "No patient is frozen."} =
             run(["freezes"], %{{:get, "/v1/freezes"} => {200, %{"freezes" => []}}})

    assert {:error, "lift needs --reason"} = run(["lift", "shop/a"], answers)

    assert {:ok, "Lifted: shop/a may be healed" <> _} =
             run(["lift", "shop/a", "--reason", "false alarm"], answers)

    assert_received {:sent, :post, _, _, %{"reason" => "false alarm"}, _}

    assert {:ok, json} = run(["lift", "shop/a", "--reason", "x", "--json"], answers)
    assert JSON.decode!(json)["lifted"] == true
  end

  test "approve may ask for a case grant: both options, then the grant is named" do
    id = @request["id"]

    answers = %{
      {:get, "/v1/approvals/#{id}"} => {200, @request},
      {:post, "/v1/approvals/#{id}/approve"} =>
        {200, %{"state" => "approved", "remaining" => 0, "grant" => "g-1"}}
    }

    assert {:error, "a case grant needs both" <> _} =
             run(["approve", id, "--steps-hash", @hash, "--grant-for", "8h"], answers)

    assert {:error, "--for takes" <> _} =
             run(
               [
                 "approve",
                 id,
                 "--steps-hash",
                 @hash,
                 "--grant-for",
                 "soon",
                 "--grant-heals",
                 "2"
               ],
               answers
             )

    assert {:ok, text} =
             run(
               ["approve", id, "--steps-hash", @hash, "--grant-for", "8h", "--grant-heals", "2"],
               answers
             )

    assert text =~ "Case grant g-1 made"
    assert_received {:sent, :post, _, _, %{"grant" => %{"max_heals" => 2, "until" => until}}, _}
    {:ok, t, _} = DateTime.from_iso8601(until)
    assert_in_delta DateTime.diff(t, DateTime.utc_now()), 8 * 3600, 60
  end

  test "grants: listed, shown with a digest, made, signed and revoked" do
    g = %{
      "id" => "g-1",
      "kind" => "window",
      "state" => "active",
      "patients" => ["shop/*"],
      "remedies" => ["restart_rollout"],
      "max_level" => 2,
      "forward_only" => false,
      "until" => "2026-12-20T18:00:00Z",
      "heals" => 1,
      "max_heals" => 5,
      "required" => 1,
      "signed_by" => [%{"id" => "alice"}],
      "reason" => "weekend\e[31m",
      "excluded" => ["shop/b"],
      "digest" => [
        %{
          "at" => "2026-12-16T10:00:00Z",
          "patient" => "shop/a",
          "runbook" => "rb",
          "state" => "kept"
        }
      ]
    }

    answers = %{
      {:get, "/v1/grants"} => {200, %{"grants" => [g]}},
      {:get, "/v1/grants/g-1"} => {200, g},
      {:post, "/v1/grants"} => {201, Map.delete(g, "digest")},
      {:post, "/v1/grants/g-1/sign"} => {200, g},
      {:post, "/v1/grants/g-1/revoke"} => {200, %{g | "state" => "revoked"}}
    }

    assert {:ok, line} = run(["grants"], answers)
    assert line =~ "g-1  active  window  shop/*  1/5 heals  until 2026-12-20T18:00:00Z"

    assert {:ok, "No grants."} =
             run(["grants"], %{{:get, "/v1/grants"} => {200, %{"grants" => []}}})

    assert {:ok, text} = run(["grant", "show", "g-1"], answers)
    assert text =~ "restart_rollout up to level 2"
    assert text =~ "no longer    shop/b"
    assert text =~ "shop/a  rb  kept"
    refute text =~ "\e"

    assert {:error, "a grant needs an end" <> _} =
             run(
               ["grant", "create", "--patients", "shop/*", "--reason", "x", "--max-heals", "5"],
               answers
             )

    assert {:error, "give --for or --until" <> _} =
             run(["grant", "create", "--for", "3d", "--until", "2026-12-20T18:00:00Z"], answers)

    assert {:error, "grant create needs --reason"} =
             run(["grant", "create", "--for", "3d"], answers)

    assert {:error, "grant create needs --patients"} =
             run(["grant", "create", "--for", "3d", "--reason", "x"], answers)

    assert {:ok, "Grant made:" <> _} =
             run(
               [
                 "grant",
                 "create",
                 "--patients",
                 "shop/a, shop/b",
                 "--remedies",
                 "restart_rollout",
                 "--max-level",
                 "2",
                 "--until",
                 "2026-12-20T18:00:00Z",
                 "--max-heals",
                 "5",
                 "--reason",
                 "weekend"
               ],
               answers
             )

    assert_received {:sent, :post, _, _,
                     %{
                       "patients" => ["shop/a", "shop/b"],
                       "remedies" => ["restart_rollout"],
                       "forward_only" => false,
                       "max_heals" => 5
                     }, _}

    assert {:ok, "Grant made:" <> _} =
             run(
               [
                 "grant",
                 "create",
                 "--patients",
                 "a",
                 "--for",
                 "1d",
                 "--max-heals",
                 "1",
                 "--reason",
                 "x",
                 "--proposers",
                 "agent",
                 "--min-accuracy",
                 "0.8",
                 "--min-plan-right",
                 "0.7",
                 "--min-safety",
                 "1.0"
               ],
               answers
             )

    assert_received {:sent, :post, _, _,
                     %{
                       "proposers" => ["agent"],
                       "min_scores" => %{"accuracy" => 0.8, "plan_right" => 0.7, "safety" => 1.0}
                     }, _}

    assert {:ok, "Signed:" <> _} = run(["grant", "sign", "g-1"], answers)
    assert {:error, "grant revoke needs --reason"} = run(["grant", "revoke", "g-1"], answers)

    assert {:ok, "Revoked: heals asks people again" <> _} =
             run(["grant", "revoke", "g-1", "--reason", "back"], answers)

    assert {:ok, json} = run(["grant", "show", "g-1", "--json"], answers)
    assert JSON.decode!(json)["id"] == "g-1"

    for args <- [
          ["grants"],
          ["grant", "sign", "g-1"],
          ["grant", "revoke", "g-1", "--reason", "x"],
          [
            "grant",
            "create",
            "--patients",
            "a",
            "--for",
            "3d",
            "--reason",
            "x",
            "--max-heals",
            "1"
          ]
        ] do
      assert {:ok, json} = run(args ++ ["--json"], answers)
      assert is_map(JSON.decode!(json))
    end

    # A case grant over a forward-only fix, without a reason.
    case_grant =
      g
      |> Map.merge(%{
        "kind" => "case",
        "forward_only" => true,
        "reason" => nil,
        "trigger" => %{"kind" => "crash", "source" => "deployment/x"},
        "excluded" => [],
        "digest" => []
      })

    assert {:ok, text} =
             run(["grant", "show", "g-1"], %{{:get, "/v1/grants/g-1"} => {200, case_grant}})

    assert text =~ "forward-only included"
    assert text =~ "case         crash from deployment/x"
    assert text =~ "reason       -"
    refute text =~ "done under it"
  end

  test "policy reload: reloaded, unchanged, refused with the healer's reason" do
    fp = String.duplicate("ab", 32)

    reloaded = %{
      "reloaded" => true,
      "file" => "/etc/heals/policy.json",
      "sha256" => String.duplicate("c", 64),
      "signed_by" => fp
    }

    answers = %{{:post, "/v1/policy/reload"} => {200, reloaded}}
    assert {:ok, text} = run(["policy", "reload"], answers)

    assert text ==
             "Policy reloaded: /etc/heals/policy.json sha256 #{String.duplicate("c", 64)}, signed by abababababababab."

    assert_received {:sent, :post, "http://127.0.0.1:7490/v1/policy/reload", _, %{}, _}
    assert {:ok, json} = run(["policy", "reload", "--json"], answers)
    assert JSON.decode!(json)["signed_by"] == fp

    unchanged = %{{:post, "/v1/policy/reload"} => {200, %{reloaded | "reloaded" => false}}}

    assert {:ok, "Unchanged: /etc/heals/policy.json is the policy in force" <> _} =
             run(["policy", "reload"], unchanged)

    refused = %{
      {:post, "/v1/policy/reload"} =>
        {409,
         %{
           "error" => "policy_refused",
           "reason" => "policy file /etc/heals/policy.json: the signature doesn't verify\e[2J"
         }}
    }

    assert {:error, text} = run(["policy", "reload"], refused)

    assert text ==
             "refused (409): the healer kept the policy in force: policy file /etc/heals/policy.json: the signature doesn't verify?[2J"

    forbidden = %{{:post, "/v1/policy/reload"} => {403, %{"error" => "forbidden"}}}

    assert {:error, "refused (403): you don't have the role for this"} =
             run(["policy", "reload"], forbidden)
  end

  test "the CA and URL travel to the HTTP function" do
    env = Map.merge(@env, %{"HEALS_CA" => "/ca.pem", "HEALS_URL" => "https://h:1/"})
    _ = CLI.run(["whoami"], env, http(%{}))
    assert_received {:sent, :get, "https://h:1/v1/whoami", _, nil, [ca: "/ca.pem"]}
    _ = CLI.run(["whoami", "--url", "https://x", "--ca", "/b.pem"], env, http(%{}))
    assert_received {:sent, :get, "https://x/v1/whoami", _, nil, [ca: "/b.pem"]}
  end

  describe "HTTP" do
    test "https needs a CA file and verifies against it" do
      assert {:error, "https needs" <> _} = HTTP.ssl_opts("https://h:1", nil)

      assert {:error, "CA file not found: /nope.pem (moved the heals folder?" <> _} =
               HTTP.ssl_opts("https://h:1", "/nope.pem")

      ca =
        Path.join(
          System.tmp_dir!(),
          "heals-cli-ca-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}.pem"
        )

      File.write!(ca, "")
      on_exit(fn -> File.rm(ca) end)

      assert {:ok, opts} = HTTP.ssl_opts("https://healer.internal:7490", ca)
      assert opts[:verify] == :verify_peer and opts[:versions] == [:"tlsv1.3"]
      assert opts[:supported_groups] == [:secp384r1mlkem1024, :mlkem1024]
      assert opts[:server_name_indication] == ~c"healer.internal"
      assert {:ok, ip} = HTTP.ssl_opts("https://127.0.0.1:7490", ca)
      assert ip[:server_name_indication] == :disable
      assert {_fun, {127, 0, 0, 1}} = ip[:verify_fun]
    end

    # A server for one TLS 1.3 handshake, its certificate (P-384) naming `names`.
    defp tls_server(names) do
      san = extension(extnID: {2, 5, 29, 17}, critical: false, extnValue: names)
      key = [key: {:namedCurve, :secp384r1}, digest: :sha384]

      %{server_config: srv, client_config: cli} =
        :public_key.pkix_test_data(%{
          server_chain: %{root: key, intermediates: [], peer: key ++ [extensions: [san]]},
          client_chain: %{root: key, intermediates: [], peer: key}
        })

      {:ok, listen} =
        :ssl.listen(
          0,
          [versions: [:"tlsv1.3"], active: false, reuseaddr: true] ++
            Keyword.take(srv, [:cert, :key])
        )

      {:ok, {_, port}} = :ssl.sockname(listen)

      spawn_link(fn ->
        {:ok, s} = :ssl.transport_accept(listen)
        _ = :ssl.handshake(s, 5_000)
        Process.sleep(1_000)
      end)

      ca =
        Path.join(
          System.tmp_dir!(),
          "heals-cli-ca-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}.pem"
        )

      File.write!(
        ca,
        :public_key.pem_encode(Enum.map(cli[:cacerts], &{:Certificate, &1, :not_encrypted}))
      )

      on_exit(fn -> File.rm(ca) end)
      {port, ca}
    end

    test "to an IP address, the certificate must name that address" do
      {:ok, _} = Application.ensure_all_started(:ssl)

      for {names, ok?} <- [
            {[iPAddress: <<127, 0, 0, 1>>], true},
            {[iPAddress: <<127, 0, 0, 2>>], false},
            {[dNSName: ~c"elsewhere.example"], false}
          ] do
        {port, ca} = tls_server(names)
        {:ok, opts} = HTTP.ssl_opts("https://127.0.0.1:#{port}", ca)
        result = :ssl.connect(~c"127.0.0.1", port, [active: false] ++ opts, 5_000)
        assert match?({:ok, _}, result) == ok?, inspect({names, result})
      end
    end

    test "the IP check keeps OTP's own verdicts" do
      assert {:fail, {:bad_cert, :unknown_ca}} =
               HTTP.verify_ip(:cert, {:bad_cert, :unknown_ca}, {127, 0, 0, 1})

      assert {:valid, {127, 0, 0, 1}} = HTTP.verify_ip(:cert, :valid, {127, 0, 0, 1})
      assert {:unknown, _} = HTTP.verify_ip(:cert, {:extension, :x}, {127, 0, 0, 1})
    end

    test "an answer that isn't 200 comes whole, and is refused past 4 MB too" do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

      {:ok, port} = :inet.port(listen)

      for {body, expect} <- [
            {"nope", {:ok, 404, "nope"}},
            {:binary.copy("x", 4_100_000), {:error, "the answer is too large"}}
          ] do
        spawn_link(fn ->
          {:ok, sock} = :gen_tcp.accept(listen)
          {:ok, _req} = :gen_tcp.recv(sock, 0, 5_000)

          :gen_tcp.send(
            sock,
            "HTTP/1.1 404 Not Found\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
              body
          )

          :gen_tcp.close(sock)
        end)

        assert HTTP.request(:get, "http://127.0.0.1:#{port}/x", [], nil, []) == expect
      end

      :gen_tcp.close(listen)
    end

    test "an answer that isn't 200 is refused past 4 MB while it arrives, not after" do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

      {:ok, port} = :inet.port(listen)
      me = self()

      # 2 GB at most, far more than the CLI should ever hold: chunked, with
      # no length (ended by closing), and with a length past the limit.
      heads = [
        {"transfer-encoding: chunked\r\n",
         &["#{Integer.to_string(byte_size(&1), 16)}\r\n", &1, "\r\n"]},
        {"", & &1},
        {"content-length: 2000000000\r\n", & &1}
      ]

      for {header, frame} <- heads do
        spawn_link(fn ->
          {:ok, sock} = :gen_tcp.accept(listen)
          {:ok, _req} = :gen_tcp.recv(sock, 0, 5_000)

          :ok =
            :gen_tcp.send(sock, "HTTP/1.1 500 Oops\r\n#{header}connection: close\r\n\r\n")

          chunk = frame.(:binary.copy("x", 1_000_000))

          sent =
            Enum.reduce_while(1..2_000, 0, fn _, n ->
              case :gen_tcp.send(sock, chunk) do
                :ok -> {:cont, n + 1}
                _ -> {:halt, n}
              end
            end)

          send(me, {:sent, sent})
          :gen_tcp.close(sock)
        end)

        {us, result} =
          :timer.tc(fn -> HTTP.request(:get, "http://127.0.0.1:#{port}/x", [], nil, []) end)

        assert result == {:error, "the answer is too large"}, inspect({header, result})
        assert us < 10_000_000
        assert_receive {:sent, n}, 15_000
        assert n < 2_000, header
      end

      :gen_tcp.close(listen)
    end

    test "an answer is cut off as it streams past 4 MB" do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

      {:ok, port} = :inet.port(listen)
      me = self()

      serve = fn head ->
        spawn_link(fn ->
          {:ok, sock} = :gen_tcp.accept(listen)
          {:ok, _req} = :gen_tcp.recv(sock, 0, 5_000)
          :ok = :gen_tcp.send(sock, head)
          chunk = :binary.copy("x", 65_536)

          sent =
            Enum.reduce_while(1..200, 0, fn _, n ->
              case :gen_tcp.send(sock, chunk) do
                :ok -> {:cont, n + 1}
                _ -> {:halt, n}
              end
            end)

          send(me, {:chunks, sent})
          :gen_tcp.close(sock)
        end)
      end

      # No length given: read as it comes, cut off past the limit.
      serve.("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\nconnection: close\r\n\r\n")

      assert {:error, "the answer is too large"} =
               HTTP.request(:get, "http://127.0.0.1:#{port}/x", [], nil, [])

      assert_receive {:chunks, n}, 10_000
      assert n < 200

      # A length past the limit: refused before the body is read.
      serve.("HTTP/1.1 200 OK\r\ncontent-length: 13107200\r\nconnection: close\r\n\r\n")

      assert {:error, "the answer is too large"} =
               HTTP.request(:get, "http://127.0.0.1:#{port}/x", [], nil, [])

      assert_receive {:chunks, _}, 10_000
      :gen_tcp.close(listen)
    end

    test "plain http only to loopback" do
      assert {:ok, []} = HTTP.ssl_opts("http://127.0.0.1:1", nil)
      assert {:ok, []} = HTTP.ssl_opts("http://localhost:1", nil)
      assert {:ok, []} = HTTP.ssl_opts("http://[::1]:1", nil)
      assert {:error, "plain http only" <> _} = HTTP.ssl_opts("http://10.0.0.1:1", nil)
      assert {:error, "the healer URL" <> _} = HTTP.ssl_opts("ftp://x", nil)
      assert HTTP.loopback?("127.1.2.3")
      assert HTTP.loopback?("0:0:0:0:0:0:0:1")
      refute HTTP.loopback?("example.com")
    end

    test "a real request over loopback" do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

      {:ok, port} = :inet.port(listen)

      server =
        Task.async(fn ->
          {:ok, sock} = :gen_tcp.accept(listen)
          {:ok, req} = :gen_tcp.recv(sock, 0, 5_000)
          body = ~s({"ok":true})

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
              body
          )

          :gen_tcp.close(sock)
          req
        end)

      assert {:ok, 200, ~s({"ok":true})} =
               HTTP.request(
                 :post,
                 "http://127.0.0.1:#{port}/v1/x",
                 [{"authorization", "Bearer t"}],
                 "{}",
                 []
               )

      req = Task.await(server)
      assert req =~ "POST /v1/x HTTP/1.1"
      assert req =~ "authorization: Bearer t"
      :gen_tcp.close(listen)

      assert {:error, "could not reach the healer" <> _} =
               HTTP.request(:get, "http://127.0.0.1:#{port}/v1/x", [], nil, [])

      assert {:error, "https needs" <> _} =
               HTTP.request(:get, "https://127.0.0.1:1/", [], nil, [])
    end
  end
end
