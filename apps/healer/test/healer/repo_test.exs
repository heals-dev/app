defmodule Healer.RepoTest do
  # Not async: one test sets PGHOST, which the others would read.
  use ExUnit.Case, async: false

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

  test "a URL's query can't undo TLS or hide a remote host" do
    # ?hostname= with an empty host, and ?ssl=false.
    assert_raise ArgumentError, ~r/db.internal is not loopback/, fn ->
      Repo.secure(url: "ecto:///heals?hostname=db.internal")
    end

    assert_raise ArgumentError, ~r/db.internal is not loopback/, fn ->
      Repo.secure(url: "ecto://u:p@localhost/heals?hostname=db.internal")
    end

    {:ok, config} =
      Repo.secure(url: "ecto://u:p@db.example/heals?ssl=false", ssl_cacertfile: "/ca.pem")

    refute Keyword.has_key?(config, :url)
    assert config[:hostname] == "db.example"
    assert config[:database] == "heals"
    assert config[:ssl][:verify] == :verify_peer
    assert config[:ssl][:server_name_indication] == ~c"db.example"

    {:ok, config} =
      Repo.secure(
        url: "ecto:///heals?hostname=db.example&ssl=false",
        ssl_cacertfile: "/ca.pem"
      )

    assert config[:ssl][:server_name_indication] == ~c"db.example"

    # What Ecto merges after init/2 changes nothing: there is no URL left.
    assert {:ok, final} = Ecto.Repo.Supervisor.init_config(:runtime, Repo, :healer, [])
    refute Keyword.has_key?(final, :url)

    # Every endpoint is checked.
    assert_raise ArgumentError, ~r/10.0.0.9 is not loopback/, fn ->
      Repo.secure(endpoints: [{"localhost", 5432}, {"10.0.0.9", 5432}])
    end

    assert {:ok, _} = Repo.secure(endpoints: [{"127.0.0.1", 5432}, {~c"localhost", 5433}])
  end

  test "the host can come from a URL" do
    {:ok, config} =
      Repo.secure(url: "ecto://u:p@pg.example:5432/heals", ssl_cacertfile: "/ca.pem")

    assert config[:ssl][:server_name_indication] == ~c"pg.example"
  end

  describe "with no host in config, PGHOST" do
    setup do
      old = System.get_env("PGHOST")

      on_exit(fn ->
        if old, do: System.put_env("PGHOST", old), else: System.delete_env("PGHOST")
      end)
    end

    test "is checked, and pinned so Postgrex connects to the host checked" do
      System.put_env("PGHOST", "db.remote")

      assert_raise ArgumentError, ~r/db.remote is not loopback/, fn -> Repo.secure([]) end

      assert_raise ArgumentError, ~r/db.remote is not loopback/, fn ->
        Repo.secure(url: "ecto:///heals")
      end

      {:ok, config} = Repo.secure(ssl_cacertfile: "/ca.pem")
      assert config[:hostname] == "db.remote"
      assert config[:ssl][:server_name_indication] == ~c"db.remote"

      # A host in config or URL still wins over PGHOST, as in Postgrex.
      assert {:ok, config} = Repo.secure(hostname: "127.0.0.1")
      assert Keyword.get_values(config, :hostname) == ["127.0.0.1"]

      System.put_env("PGHOST", "127.0.0.1")
      assert {:ok, config} = Repo.secure([])
      assert config[:hostname] == "127.0.0.1"
      refute Keyword.has_key?(config, :ssl)

      System.delete_env("PGHOST")
      assert {:ok, config} = Repo.secure([])
      assert config[:hostname] == "localhost"
    end

    test "naming a Unix socket is local" do
      System.put_env("PGHOST", "/var/run/postgresql")
      assert {:ok, config} = Repo.secure([])
      assert config[:socket_dir] == "/var/run/postgresql"
      refute Keyword.has_key?(config, :hostname)

      System.put_env("PGHOST", "@pg")
      assert {:ok, config} = Repo.secure([])
      assert config[:socket] == <<0, "pg">>

      # A socket in config is local whatever the hostname.
      assert {:ok, _} = Repo.secure(socket_dir: "/tmp", hostname: "db.remote")
    end
  end
end
