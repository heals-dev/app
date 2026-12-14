defmodule Heals.LoginTest do
  use ExUnit.Case, async: true

  alias Heals.{CLI, HTTP, Login}

  @issuer "https://idp.example"
  @client "heals-cli"

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "heals-login-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}"
      )

    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, agent} = Agent.start_link(fn -> %{now: 1_800_000_000, polls: 0} end)
    %{session_file: Path.join([dir, "cfg", "login.json"]), agent: agent}
  end

  defp jwt(claims) do
    b64 = &Base.url_encode64(&1, padding: false)

    b64.(JSON.encode!(%{"alg" => "ES256", "typ" => "JWT"})) <>
      "." <> b64.(JSON.encode!(claims)) <> ".c2ln"
  end

  defp now(agent), do: Agent.get(agent, & &1.now)

  defp id_token(agent, overrides \\ %{}) do
    now = now(agent)

    %{
      "iss" => @issuer,
      "aud" => @client,
      "sub" => "u-alice",
      "email" => "alice@example.com",
      "iat" => now,
      "exp" => now + 600
    }
    |> Map.merge(overrides)
    |> Map.reject(fn {_k, v} -> v == :drop end)
    |> jwt()
  end

  # A fake provider: discovery, device authorization, and a token endpoint
  # whose answers come from `script` (one per poll; the last repeats).
  defp idp(agent, script, opts \\ []) do
    me = self()

    fn method, url, headers, body, http_opts ->
      send(me, {:http, method, url, headers, body, http_opts})
      form = if body, do: URI.decode_query(body), else: %{}

      case {method, URI.parse(url).path} do
        {:get, "/.well-known/openid-configuration"} ->
          {:ok, 200, JSON.encode!(discovery(opts))}

        {:post, "/device"} ->
          Agent.update(agent, &Map.put(&1, :nonce, form["nonce"]))

          {:ok, 200, JSON.encode!(opts[:device] || device())}

        {:post, "/token"} ->
          token_answer(agent, script, form)
      end
    end
  end

  defp token_answer(agent, script, form) do
    n = Agent.get_and_update(agent, &{&1.polls, %{&1 | polls: &1.polls + 1}})
    answer = Enum.at(script, n) || List.last(script)
    {status, body} = if is_function(answer), do: answer.(form), else: answer
    {:ok, status, if(is_binary(body), do: body, else: JSON.encode!(body))}
  end

  defp discovery(opts) do
    Map.merge(
      %{
        "issuer" => @issuer,
        "device_authorization_endpoint" => @issuer <> "/device",
        "token_endpoint" => @issuer <> "/token"
      },
      opts[:discovery] || %{}
    )
  end

  defp device do
    %{
      "device_code" => "dc-1",
      "user_code" => "WDJB-MJHT",
      "verification_uri" => @issuer <> "/activate",
      "interval" => 2,
      "expires_in" => 30
    }
  end

  defp deps(agent) do
    me = self()

    %{
      sleep: fn ms ->
        send(me, {:slept, ms})
        Agent.update(agent, &%{&1 | now: &1.now + div(ms, 1000)})
      end,
      say: &send(me, {:said, &1}),
      now: fn -> now(agent) end
    }
  end

  defp tokens(agent) do
    {200,
     %{
       "id_token" => id_token(agent),
       "access_token" => "at-1",
       "refresh_token" => "rt-1",
       "expires_in" => 600
     }}
  end

  defp login(agent, file, script, opts \\ [], argv \\ []) do
    Agent.update(agent, &%{&1 | polls: 0})

    CLI.run(
      ["login", "--issuer", @issuer, "--client-id", @client, "--login-file", file] ++ argv,
      %{},
      idp(agent, script, opts),
      deps(agent)
    )
  end

  defp mode(path), do: File.stat!(path).mode |> Bitwise.band(0o777)

  test "device flow: shows the code, polls, saves the session 0600, never prints a token",
       %{agent: agent, session_file: file} do
    pending = {400, %{"error" => "authorization_pending"}}
    slow = {400, %{"error" => "slow_down"}}
    me = self()

    last = fn form ->
      send(me, {:polled, form})
      tokens(agent)
    end

    assert {:ok, text} = login(agent, file, [pending, slow, pending, last])

    assert text ==
             "Signed in to #{@issuer} as alice@example.com. Session saved in #{file} (mode 0600)."

    assert_received {:said, said}
    assert said =~ "open #{@issuer}/activate" and said =~ "WDJB-MJHT"
    assert_received {:polled, %{"device_code" => "dc-1", "client_id" => @client}}

    # The interval, then 5 s more after slow_down.
    assert_received {:slept, 2_000}
    assert_received {:slept, 2_000}
    assert_received {:slept, 7_000}
    assert_received {:slept, 7_000}

    # The device request carried the client id, the scope and a nonce.
    assert_received {:http, :post, "https://idp.example/device", _, body, opts}

    assert %{"client_id" => @client, "scope" => "openid profile email", "nonce" => _} =
             URI.decode_query(body)

    assert opts[:idp] == true and opts[:content_type] == "application/x-www-form-urlencoded"

    assert mode(file) == 0o600
    assert mode(Path.dirname(file)) == 0o700
    session = file |> File.read!() |> JSON.decode!()

    assert %{
             "issuer" => @issuer,
             "send" => "id_token",
             "refresh_token" => "rt-1",
             "subject" => "u-alice"
           } = session

    refute Map.has_key?(session, "nonce")
    refute text =~ session["id_token"] or said =~ session["id_token"]
    # No temporary file left behind.
    assert File.ls!(Path.dirname(file)) == ["login.json"]

    # The API gets the ID token as the bearer.
    api = fn :get, "http://127.0.0.1:7490/v1/whoami", headers, nil, _ ->
      send(me, {:bearer, headers})

      {:ok, 200,
       JSON.encode!(%{
         "id" => "alice",
         "name" => "Alice",
         "roles" => [],
         "auth" => %{"method" => "oidc", "issuer" => @issuer, "subject" => "u-alice"}
       })}
    end

    env = %{"HEALS_URL" => "http://127.0.0.1:7490", "HEALS_LOGIN_FILE" => file}
    assert {:ok, who} = CLI.run(["whoami"], env, api, deps(agent))
    assert who =~ "signed in: oidc u-alice at #{@issuer}"
    assert_received {:bearer, [{"authorization", "Bearer " <> bearer} | _]}
    assert bearer == session["id_token"]

    # A personal token, when configured, wins.
    env2 = Map.put(env, "HEALS_TOKEN", "heals_tok")
    assert {:ok, _} = CLI.run(["whoami"], env2, api, deps(agent))
    assert_received {:bearer, [{"authorization", "Bearer heals_tok"} | _]}

    assert {:ok, "Signed out: removed " <> _} =
             CLI.run(["logout", "--login-file", file], %{}, api)

    assert {:ok, "Not signed in."} = CLI.run(["logout", "--login-file", file], %{}, api)
    assert {:error, "no token: " <> msg} = CLI.run(["whoami"], env, api, deps(agent))
    assert msg =~ "heals login"
  end

  test "an expiring session is refreshed; without a refresh token it asks for login",
       %{agent: agent, session_file: file} do
    assert {:ok, _} = login(agent, file, [tokens(agent)])
    old = JSON.decode!(File.read!(file))

    Agent.update(agent, &%{&1 | now: &1.now + 560})
    fresh = id_token(agent)
    me = self()

    refresh = fn form ->
      send(me, {:refresh, form})
      {200, %{"id_token" => fresh, "expires_in" => 600}}
    end

    Agent.update(agent, &%{&1 | polls: 0})
    with_http = &Map.put(deps(agent), :http, &1)
    assert {:ok, ^fresh, nil} = Login.token(file, with_http.(idp(agent, [refresh])))
    assert_received {:refresh, %{"grant_type" => "refresh_token", "refresh_token" => "rt-1"}}
    new = JSON.decode!(File.read!(file))
    assert new["id_token"] == fresh and new["refresh_token"] == "rt-1"
    assert new["expires_at"] > old["expires_at"]
    assert mode(file) == 0o600

    # Still fresh: no request.
    assert {:ok, ^fresh, nil} =
             Login.token(file, with_http.(fn _, _, _, _, _ -> flunk("no request") end))

    # The provider refuses the refresh.
    Agent.update(agent, &%{&1 | now: &1.now + 600, polls: 0})
    refused = {400, %{"error" => "invalid_grant", "error_description" => "revoked\n\e[31m"}}
    assert {:error, text} = Login.token(file, with_http.(idp(agent, [refused])))
    assert text =~ "could not refresh your sign-in" and text =~ "invalid_grant: revoked"
    assert text =~ "run heals login"
    refute text =~ "\e"

    Agent.update(agent, &%{&1 | polls: 0})

    assert {:error, "could not refresh your sign-in (the provider answered 502)" <> _} =
             Login.token(file, with_http.(idp(agent, [{502, "bad gateway"}])))

    # No refresh token.
    File.write!(file, JSON.encode!(Map.delete(new, "refresh_token")))

    assert {:error, "your sign-in to https://idp.example expired: run heals login"} =
             Login.token(file, deps(agent))

    # Others can read it: refused, whatever it holds.
    File.write!(file, JSON.encode!(Map.put(new, "expires_at", now(agent) + 3_600)))
    assert {:ok, _, nil} = Login.token(file, deps(agent))

    for mode <- [0o640, 0o604, 0o620] do
      File.chmod!(file, mode)
      assert {:error, "the session file " <> text} = Login.token(file, deps(agent))
      assert text =~ "can be read by others"
    end

    File.chmod!(file, 0o600)

    File.write!(file, "{}")
    assert {:error, "the session file " <> _} = Login.token(file, deps(agent))
    File.write!(file, JSON.encode!(Map.delete(new, "id_token")))
    assert {:error, "the session file " <> _} = Login.token(file, deps(agent))
    assert :none = Login.token(file <> ".missing", deps(agent))
    assert :none = Login.token(nil, deps(agent))

    assert {:error, "can't read the session file" <> _} =
             Login.token(Path.dirname(file), deps(agent))
  end

  test "denied, expired, and the code running out", %{agent: agent, session_file: file} do
    assert {:error, "sign-in was denied"} =
             login(agent, file, [{400, %{"error" => "access_denied"}}])

    assert {:error, "the code expired" <> _} =
             login(agent, file, [{400, %{"error" => "expired_token"}}])

    refused = {401, %{"error" => "invalid_client", "error_description" => "unknown client"}}

    assert {:error, "the provider refused: invalid_client: unknown client"} =
             login(agent, file, [refused])

    assert {:error, "the provider answered 500"} = login(agent, file, [{500, "oops"}])

    # expires_in 30 s, interval 2 s: it stops polling by itself.
    assert {:error, "the code expired" <> _} =
             login(agent, file, [{400, %{"error" => "authorization_pending"}}])

    refute File.exists?(file)
  end

  test "the provider and its answers are checked", %{agent: agent, session_file: file} do
    ok = [tokens(agent)]

    assert {:error, "the provider calls itself \"https://evil.example\", not https://idp.example"} =
             login(agent, file, ok, discovery: %{"issuer" => "https://evil.example"})

    assert {:error, "the provider doesn't offer the device authorization grant"} =
             login(agent, file, ok, discovery: %{"device_authorization_endpoint" => nil})

    assert {:error, "the provider has no token endpoint"} =
             login(agent, file, ok, discovery: %{"token_endpoint" => nil})

    assert {:error, "the provider's device authorization answer is incomplete"} =
             login(agent, file, ok, device: %{"device_code" => "x"})

    for {claims, why} <- [
          {%{"iss" => "https://evil.example"}, "another issuer"},
          {%{"aud" => "someone-else"}, "another client"},
          {%{"exp" => 1}, "expired"},
          {%{"exp" => :drop}, "expired"},
          {%{"nonce" => "not-mine"}, "nonce"}
        ] do
      assert {:error, text} =
               login(agent, file, [{200, %{"id_token" => id_token(agent, claims)}}])

      assert text =~ why
    end

    assert {:error, "the provider sent no id_token"} =
             login(agent, file, [{200, %{"access_token" => "x"}}])

    assert {:error, "the provider's token is not a JWT"} =
             login(agent, file, [{200, %{"id_token" => "opaque"}}])

    assert {:error, "the provider's answer is not a JSON object"} =
             login(agent, file, [{200, "[]"}])

    # The nonce the provider echoes back must be ours.
    echo = fn _ ->
      {200, %{"id_token" => id_token(agent, %{"nonce" => Agent.get(agent, & &1.nonce)})}}
    end

    assert {:ok, _} = login(agent, file, [echo])

    # Sending the access token: an opaque one lasts expires_in.
    opaque = {200, %{"access_token" => "opaque-at", "expires_in" => 120}}
    assert {:ok, _} = login(agent, file, [opaque], [], ~w(--send access_token))

    assert %{"send" => "access_token", "access_token" => "opaque-at", "expires_at" => exp} =
             JSON.decode!(File.read!(file))

    assert exp == now(agent) + 120

    assert {:error, "--send is id_token or access_token"} =
             login(agent, file, [], [], ~w(--send code))
  end

  test "what login needs", %{agent: agent} do
    http = idp(agent, [])
    home = %{"HOME" => "/tmp/x"}
    assert {:error, "login needs --issuer" <> _} = CLI.run(["login"], home, http)

    assert {:error, "login needs --client-id" <> _} =
             CLI.run(["login", "--issuer", @issuer], home, http)

    assert {:error, "set HEALS_LOGIN_FILE" <> _} = CLI.run(["login"], %{}, http)
    assert {:error, "set HEALS_LOGIN_FILE" <> _} = CLI.run(["logout"], %{}, http)

    argv = ~w(login --issuer #{@issuer} --client-id c --login-file /nonexistent-heals/l.json)

    assert {:error, "the provider answered 404 for " <> _} =
             CLI.run(argv, %{}, fn _, _, _, _, _ -> {:ok, 404, ""} end, deps(agent))

    assert {:error, "boom"} =
             CLI.run(argv, %{}, fn _, _, _, _, _ -> {:error, "boom"} end, deps(agent))

    assert Login.path([], %{"XDG_CONFIG_HOME" => "/x"}) == "/x/heals/login.json"
    assert Login.path([], %{"HOME" => "/h"}) == "/h/.config/heals/login.json"
    assert Login.path([], %{"HEALS_LOGIN_FILE" => "/f"}) == "/f"
    assert Login.path([login_file: "/o"], %{"HEALS_LOGIN_FILE" => "/f"}) == "/o"
    assert Login.path([], %{}) == nil

    # The environment instead of flags; a folder that can't be made, even as
    # root: its parent is a regular file.
    blocker =
      Path.join(
        System.tmp_dir!(),
        "heals-login-blocker-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}"
      )

    File.write!(blocker, "")
    on_exit(fn -> File.rm(blocker) end)

    env = %{
      "HEALS_OIDC_ISSUER" => @issuer,
      "HEALS_OIDC_CLIENT_ID" => @client,
      "HEALS_LOGIN_FILE" => Path.join([blocker, "x", "l.json"])
    }

    assert {:error, "can't save the session" <> _} =
             CLI.run(["login"], env, idp(agent, [tokens(agent)]), deps(agent))

    assert {:error, "can't remove" <> _} = CLI.run(["logout"], %{"HEALS_LOGIN_FILE" => "/"}, http)
  end

  # The files a function creates: the paths it opens or writes, traced.
  defp files_created(fun) do
    me = self()

    collector =
      spawn_link(fn ->
        collect = fn collect, acc ->
          receive do
            {:trace, ^me, :call, {:file, _f, [path | _]}} -> collect.(collect, [path | acc])
            {:get, from} -> send(from, {:paths, Enum.reverse(acc)})
          end
        end

        collect.(collect, [])
      end)

    :erlang.trace_pattern({:file, :open, 2}, true, [:global])
    :erlang.trace_pattern({:file, :write_file, 3}, true, [:global])
    :erlang.trace(me, true, [:call, {:tracer, collector}])

    try do
      fun.()
    after
      :erlang.trace(me, false, [:call])
      ref = :erlang.trace_delivered(me)
      assert_receive {:trace_delivered, ^me, ^ref}
    end

    send(collector, {:get, me})
    assert_receive {:paths, paths}
    Enum.map(paths, &to_string/1)
  end

  test "the session file is never created where others could open it",
       %{session_file: file} do
    # A folder others may list and open files in.
    dir = Path.dirname(file)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o755)

    created = files_created(fn -> assert :ok = Login.save(file, %{"id_token" => "secret"}) end)
    assert created != []

    # Made in a folder of its own, only the owner's, never directly here.
    for path <- created do
      refute Path.dirname(path) == dir, path
      assert Path.dirname(Path.dirname(path)) == dir, path
    end

    assert mode(file) == 0o600
    assert File.ls!(dir) == ["login.json"]
    assert mode(dir) == 0o755

    # Saved again over the old one.
    assert :ok = Login.save(file, %{"id_token" => "newer"})
    assert File.ls!(dir) == ["login.json"]
    assert %{"id_token" => "newer"} = file |> File.read!() |> JSON.decode!()
  end

  test "TLS to the provider: system CAs or a pinned CA, http only to loopback" do
    assert {:ok, opts} = HTTP.idp_ssl_opts("https://idp.example/x", nil)
    assert opts[:verify] == :verify_peer and opts[:versions] == [:"tlsv1.3"]
    assert is_list(opts[:cacerts]) and opts[:server_name_indication] == ~c"idp.example"

    ca =
      Path.join(
        System.tmp_dir!(),
        "heals-idp-ca-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}.pem"
      )

    File.write!(ca, "x")
    on_exit(fn -> File.rm(ca) end)
    assert {:ok, opts} = HTTP.idp_ssl_opts("https://127.0.0.1:8443/x", ca)
    assert opts[:cacertfile] == to_charlist(ca) and opts[:server_name_indication] == :disable

    assert {:error, "CA file not found: /nope"} =
             HTTP.idp_ssl_opts("https://idp.example", "/nope")

    assert {:ok, []} = HTTP.idp_ssl_opts("http://localhost:5556/x", nil)
    assert {:error, "plain http only" <> _} = HTTP.idp_ssl_opts("http://idp.example/x", nil)
    assert {:error, "the provider URL" <> _} = HTTP.idp_ssl_opts("ftp://x", nil)

    # A real request through the provider profile, to a closed loopback port.
    assert {:error, "could not reach the provider: " <> _} =
             HTTP.request(:post, "http://127.0.0.1:1/token", [], "a=b",
               idp: true,
               content_type: "application/x-www-form-urlencoded"
             )
  end
end
