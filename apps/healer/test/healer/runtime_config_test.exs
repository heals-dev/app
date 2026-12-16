defmodule Healer.RuntimeConfigTest do
  @moduledoc "config/runtime.exs: settings that must not fail open or print a secret."
  use ExUnit.Case, async: false

  @vars ~w(HEALS_KILL_SWITCH HEALS_AUTONOMY HEALS_INGEST_TOKENS HEALS_INTENT_LOG_ANCHOR
            HEALS_INTENT_LOG_KEY HEALS_INSECURE_LOOPBACK HEALS_INGEST_INSECURE_LOOPBACK
            HEALS_APPROVALS_TRUSTED_PROXIES HEALS_INGEST_TRUSTED_PROXIES
            HEALS_APPROVALS_FORWARDED_HEADER HEALS_INGEST_FORWARDED_HEADER
            HEALS_GRANT_MAX_DAYS HEALS_GRANT_MAX_HEALS)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    Enum.each(@vars, &System.delete_env/1)
  end

  defp healer(env, config_env \\ :test) do
    Enum.each(env, fn {k, v} -> System.put_env(k, v) end)
    Config.Reader.read!("config/runtime.exs", env: config_env)[:healer] || []
  end

  test "HEALS_INTENT_LOG_KEY: the tests' published key is refused outside the tests" do
    published = Application.fetch_env!(:healer, :intent_log)[:key]
    random = String.duplicate("r", 32)

    for env <- [:dev, :prod] do
      assert_raise ArgumentError, ~r/published key/, fn ->
        healer(%{"HEALS_INTENT_LOG_KEY" => published}, env)
      end

      assert healer(%{"HEALS_INTENT_LOG_KEY" => random}, env)[:intent_log][:key] == random
    end

    assert healer(%{"HEALS_INTENT_LOG_KEY" => published})[:intent_log][:key] == published
  end

  test "config.exs: only the tests carry a fixed intent log key" do
    for env <- [:dev, :prod] do
      key = Config.Reader.read!("config/config.exs", env: env)[:healer][:intent_log][:key]
      assert key == nil or key != Application.fetch_env!(:healer, :intent_log)[:key]
    end
  end

  test "plaintext probe link and tokenless ingest are explicit opt-ins outside test" do
    for env <- [:dev, :prod] do
      healer = Config.Reader.read!("config/config.exs", env: env)[:healer]
      refute healer[:probe_link][:insecure_loopback], "probe link, #{env}"
      refute healer[:http_ingest][:insecure_loopback], "ingest, #{env}"
    end

    healer =
      healer(%{"HEALS_INSECURE_LOOPBACK" => "1", "HEALS_INGEST_INSECURE_LOOPBACK" => "1"})

    assert healer[:probe_link][:insecure_loopback]
    assert healer[:http_ingest][:insecure_loopback]
  end

  test "trusted proxies: none by default; CIDRs from the environment, a bad one refused" do
    for env <- [:dev, :prod], listener <- [:approvals_api, :http_ingest] do
      cfg = Config.Reader.read!("config/config.exs", env: env)[:healer][listener]
      assert cfg[:trusted_proxies] == []
      assert cfg[:max_connections_per_proxy] == nil
    end

    healer =
      healer(%{
        "HEALS_APPROVALS_TRUSTED_PROXIES" => "127.0.0.2/32, ::1",
        "HEALS_INGEST_TRUSTED_PROXIES" => "10.0.0.0/8",
        "HEALS_APPROVALS_FORWARDED_HEADER" => " Forwarded",
        "HEALS_INGEST_FORWARDED_HEADER" => "X-Forwarded-For"
      })

    assert healer[:approvals_api][:trusted_proxies] == ["127.0.0.2/32", "::1"]
    assert healer[:approvals_api][:forwarded_header] == "forwarded"
    assert healer[:http_ingest][:trusted_proxies] == ["10.0.0.0/8"]
    assert healer[:http_ingest][:forwarded_header] == "x-forwarded-for"

    assert_raise ArgumentError, ~r/HEALS_INGEST_TRUSTED_PROXIES/, fn ->
      healer(%{"HEALS_INGEST_TRUSTED_PROXIES" => "10.0.0.0/8,proxy.local"})
    end
  end

  test "HEALS_AUTONOMY: every mode parses in a fresh VM, before any other module names its atom" do
    # The app's ebin, not :code.which/1: under coverage the module is compiled in memory.
    ebin = Application.app_dir(:healer, "ebin")

    for mode <- ~w(observe assist autopilot) do
      {out, 0} =
        System.cmd(
          "elixir",
          ["-pa", ebin, "-e", "IO.write Healer.RuntimeConfig.autonomy(#{inspect(mode)})"],
          stderr_to_stdout: true
        )

      assert out == mode
    end

    assert_raise ArgumentError, ~r/must be one of observe, assist, autopilot/, fn ->
      Healer.RuntimeConfig.autonomy("yolo")
    end
  end

  test "HEALS_KILL_SWITCH: 1 or true is on, 0, false or empty off, anything else refused" do
    for v <- ["1", "true", "TRUE"],
        do: assert(healer(%{"HEALS_KILL_SWITCH" => v})[:healing][:kill_switch])

    for v <- ["0", "false", ""],
        do: refute(healer(%{"HEALS_KILL_SWITCH" => v})[:healing][:kill_switch])

    for v <- ["yes", "on", "2"] do
      assert_raise ArgumentError, ~r/HEALS_KILL_SWITCH/, fn ->
        healer(%{"HEALS_KILL_SWITCH" => v})
      end
    end
  end

  test "HEALS_INTENT_LOG_ANCHOR: <seq>:<hex hash> as the head is logged, anything else refused" do
    hash = :crypto.strong_rand_bytes(48)
    hex = Base.encode16(hash, case: :lower)

    assert %{seq: 42, hash: ^hash} =
             healer(%{"HEALS_INTENT_LOG_ANCHOR" => "42:#{hex}"})[:intent_log][:anchor]

    for v <- ["42", "0:#{hex}", "x:#{hex}", "42:#{String.slice(hex, 2..-1//1)}", "42:zz"] do
      assert_raise ArgumentError, ~r/HEALS_INTENT_LOG_ANCHOR/, fn ->
        healer(%{"HEALS_INTENT_LOG_ANCHOR" => v})
      end
    end
  end

  test "HEALS_AUTONOMY: one of the modes, anything else refused" do
    assert healer(%{"HEALS_AUTONOMY" => "observe"})[:healing][:mode] == :observe
    assert healer(%{"HEALS_AUTONOMY" => "autopilot"})[:healing][:mode] == :autopilot

    for v <- ["Observe", "obsrve", "ok", "kill_switch"] do
      assert_raise ArgumentError, ~r/HEALS_AUTONOMY/, fn -> healer(%{"HEALS_AUTONOMY" => v}) end
    end
  end

  test "HEALS_INGEST_TOKENS: a malformed entry is refused without printing its token" do
    secret = "tok_" <> String.duplicate("s", 40)

    assert [%{token: ^secret, patients: ["a", "b"]}, %{token: "t2", patients: :any}] =
             healer(%{"HEALS_INGEST_TOKENS" => "a,b=#{secret};*=t2"})[:http_ingest][:tokens]

    for bad <- ["#{secret}", "=#{secret}", "a,b=;#{secret}"] do
      e =
        assert_raise ArgumentError, fn ->
          healer(%{"HEALS_INGEST_TOKENS" => bad})
        end

      refute Exception.message(e) =~ "sss"
      refute inspect(e) =~ "sss"
    end
  end

  test "HEALS_GRANT_MAX_DAYS and HEALS_GRANT_MAX_HEALS: bounded whole numbers or the healer stops" do
    assert healer(%{"HEALS_GRANT_MAX_DAYS" => "90", "HEALS_GRANT_MAX_HEALS" => " 1000 "})[
             Healer.Grants
           ] == [max_days: 90, max_heals: 1000]

    for {var, bad} <- [
          {"HEALS_GRANT_MAX_DAYS", "0"},
          {"HEALS_GRANT_MAX_DAYS", "366"},
          {"HEALS_GRANT_MAX_DAYS", "30d"},
          {"HEALS_GRANT_MAX_HEALS", "10001"},
          {"HEALS_GRANT_MAX_HEALS", "-1"},
          {"HEALS_GRANT_MAX_HEALS", ""}
        ] do
      Enum.each(~w(HEALS_GRANT_MAX_DAYS HEALS_GRANT_MAX_HEALS), &System.delete_env/1)

      assert_raise ArgumentError, ~r/#{var} must be a whole number/, fn ->
        healer(%{var => bad})
      end
    end
  end
end
