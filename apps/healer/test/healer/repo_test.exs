defmodule Healer.RepoTest do
  use ExUnit.Case, async: true

  alias Healer.Repo

  test "queries and their parameters are not logged unless configured" do
    assert {:ok, config} = Repo.init(:runtime, hostname: "localhost")
    assert config[:log] == false
    assert {:ok, config} = Repo.init(:runtime, hostname: "localhost", log: :debug)
    assert config[:log] == :debug
    assert Repo.config()[:log] == false
  end

  test "loopback hosts may connect without TLS" do
    for host <- ["localhost", "127.0.0.1", "::1"] do
      assert {:ok, config} = Repo.secure(hostname: host)
      refute Keyword.has_key?(config, :ssl)
    end

    assert {:ok, _} = Repo.secure([])
  end

  test "any other host needs a CA, and then gets verified TLS with the heals profile" do
    assert_raise ArgumentError, ~r/db.internal is not loopback/, fn ->
      Repo.secure(hostname: "db.internal")
    end

    assert_raise ArgumentError, ~r/10.0.0.9 is not loopback/, fn ->
      Repo.secure(url: "ecto://u:p@10.0.0.9/heals")
    end

    {:ok, config} = Repo.secure(hostname: "db.internal", ssl_cacertfile: "/etc/heals/db-ca.pem")
    ssl = config[:ssl]
    refute Keyword.has_key?(config, :ssl_cacertfile)
    assert ssl[:verify] == :verify_peer
    assert ssl[:cacertfile] == "/etc/heals/db-ca.pem"
    assert ssl[:server_name_indication] == ~c"db.internal"
    assert ssl[:versions] == [:"tlsv1.3"]
  end

  test "a URL's host is checked, not a hostname left in config" do
    assert_raise ArgumentError, ~r/db.example is not loopback/, fn ->
      Repo.secure(hostname: "localhost", url: "ecto://u:p@db.example/heals")
    end

    {:ok, config} =
      Repo.secure(
        hostname: "localhost",
        url: "ecto://u:p@db.example/heals",
        ssl_cacertfile: "/ca.pem"
      )

    assert config[:ssl][:server_name_indication] == ~c"db.example"
    assert {:ok, _} = Repo.secure(hostname: "db.example", url: "ecto://u:p@127.0.0.1/heals")
  end

  test "the host can come from a URL" do
    {:ok, config} =
      Repo.secure(url: "ecto://u:p@pg.example:5432/heals", ssl_cacertfile: "/ca.pem")

    assert config[:ssl][:server_name_indication] == ~c"pg.example"
  end
end
