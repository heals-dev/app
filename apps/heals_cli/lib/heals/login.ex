defmodule Heals.Login do
  @moduledoc """
  `heals login`: sign in with the organisation's OpenID provider using the
  OAuth 2.0 device authorization grant (RFC 8628), made for a terminal: the
  CLI shows a short code, the person opens the provider's page on any
  device with a browser, signs in there and enters the code, and the CLI
  receives the tokens. No local web server, no browser on this machine.

  1. Discovery: `<issuer>/.well-known/openid-configuration`, whose `issuer`
     must be the one asked for exactly.
  2. `device_authorization_endpoint` with the client id, the scope and a
     nonce.
  3. Polls `token_endpoint` at the interval the provider asks for, slower on
     `slow_down`, until the person approves, denies, or the code expires.
  4. Checks the ID token it got (issuer, audience, nonce when the provider
     echoes it, not expired; the healer verifies the signature on every
     request) and saves the session in a file with mode 0600, written to a
     temporary file first and renamed.

  A session file that others may read is refused, not used: `chmod 600` it,
  or `heals login` again.

  The session file holds the tokens and where to refresh them. Before a
  request, a token that expires within a minute is refreshed with the
  refresh token, if the provider gave one; otherwise `heals login` again.
  Tokens are never printed, nor put in error messages.

  The provider is reached over https (TLS 1.3, its certificate checked
  against `--idp-ca`/`HEALS_OIDC_CA` if given, else the system's CAs; the
  host name checked), or plain http to a loopback address only.
  """

  @version 1
  @refresh_before_s 60
  @default_scope "openid profile email"

  @typedoc "What a command needs: `http`, `sleep`, `say`, `now` (unix seconds)."
  @type deps :: %{
          http: function(),
          sleep: (non_neg_integer() -> any()),
          say: (String.t() -> any()),
          now: (-> integer())
        }

  @doc "The session file: `--login-file`, `HEALS_LOGIN_FILE`, or `~/.config/heals/login.json`."
  @spec path(keyword(), map()) :: String.t() | nil
  def path(opts, env) do
    cond do
      p = opts[:login_file] -> p
      p = env["HEALS_LOGIN_FILE"] -> p
      d = env["XDG_CONFIG_HOME"] -> Path.join([d, "heals", "login.json"])
      h = env["HOME"] -> Path.join([h, ".config", "heals", "login.json"])
      true -> nil
    end
  end

  @doc "Signs in (device flow) and saves the session: `{:ok, text}` or `{:error, text}`."
  @spec login(keyword(), map(), deps()) :: {:ok, String.t()} | {:error, String.t()}
  def login(opts, env, deps) do
    issuer = opts[:issuer] || env["HEALS_OIDC_ISSUER"]
    client_id = opts[:client_id] || env["HEALS_OIDC_CLIENT_ID"]
    ca = opts[:idp_ca] || env["HEALS_OIDC_CA"]
    send = opts[:send] || "id_token"

    with {:ok, file} <- need(path(opts, env), "set HEALS_LOGIN_FILE (or --login-file)"),
         {:ok, issuer} <- need(issuer, "login needs --issuer (or HEALS_OIDC_ISSUER)"),
         {:ok, client_id} <- need(client_id, "login needs --client-id (or HEALS_OIDC_CLIENT_ID)"),
         :ok <-
           if(send in ["id_token", "access_token"],
             do: :ok,
             else: {:error, "--send is id_token or access_token"}
           ),
         {:ok, doc} <- discover(issuer, ca, deps),
         nonce = random(),
         {:ok, device} <-
           form(deps, doc["device_authorization_endpoint"], ca,
             client_id: client_id,
             scope: opts[:scope] || @default_scope,
             nonce: nonce
           ),
         {:ok, device} <- device(device),
         :ok <- tell(device, deps),
         {:ok, tokens} <- poll(doc["token_endpoint"], ca, client_id, device, deps),
         {:ok, session} <-
           session(
             tokens,
             %{
               "v" => @version,
               "issuer" => issuer,
               "client_id" => client_id,
               "token_endpoint" => doc["token_endpoint"],
               "ca" => ca && Path.expand(ca),
               "send" => send,
               "nonce" => nonce
             },
             deps
           ),
         :ok <- save(file, session) do
      {:ok, "Signed in to #{issuer} as #{who(session)}. Session saved in #{file} (mode 0600)."}
    end
  end

  @doc "Removes the session file."
  @spec logout(keyword(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def logout(opts, env) do
    with {:ok, file} <- need(path(opts, env), "set HEALS_LOGIN_FILE (or --login-file)") do
      case File.rm(file) do
        :ok -> {:ok, "Signed out: removed #{file}."}
        {:error, :enoent} -> {:ok, "Not signed in."}
        {:error, why} -> {:error, "can't remove #{file}: #{:file.format_error(why)}"}
      end
    end
  end

  @doc """
  The bearer token from a saved session, refreshed first if it expires
  within a minute: `{:ok, token, warning | nil}`, `{:error, text}`, or
  `:none` when there is no session file.
  """
  @spec token(String.t() | nil, deps()) ::
          {:ok, String.t(), String.t() | nil} | {:error, String.t()} | :none
  def token(nil, _deps), do: :none

  def token(file, deps) do
    with :ok <- private_file(file), do: read_session(file, deps)
  end

  defp read_session(file, deps) do
    case File.read(file) do
      {:ok, text} ->
        with {:ok, s} <- parse(text, file) do
          fresh(s, file, nil, deps)
        end

      {:error, :enoent} ->
        :none

      {:error, why} ->
        {:error, "can't read the session file #{file}: #{:file.format_error(why)}"}
    end
  end

  defp parse(text, file) do
    with {:ok, %{"v" => @version, "send" => send, "expires_at" => exp} = s}
         when send in ["id_token", "access_token"] and is_integer(exp) <- JSON.decode(text),
         true <- is_binary(s[send]) do
      {:ok, s}
    else
      _ -> {:error, "the session file #{file} is not one heals wrote: run heals login"}
    end
  end

  defp fresh(s, file, warning, deps) do
    cond do
      s["expires_at"] - deps.now.() > @refresh_before_s ->
        {:ok, s[s["send"]], warning}

      is_binary(s["refresh_token"]) ->
        with {:ok, s} <- refresh(s, deps),
             :ok <- save(file, s) do
          {:ok, s[s["send"]], warning}
        end

      true ->
        {:error, "your sign-in to #{s["issuer"]} expired: run heals login"}
    end
  end

  defp refresh(s, deps) do
    case form(deps, s["token_endpoint"], s["ca"],
           grant_type: "refresh_token",
           refresh_token: s["refresh_token"],
           client_id: s["client_id"]
         ) do
      {:ok, tokens} ->
        # A provider may rotate the refresh token, or keep the old one.
        tokens = Map.put_new(tokens, "refresh_token", s["refresh_token"])
        session(tokens, Map.take(s, ~w(v issuer client_id token_endpoint ca send)), deps)

      {:oauth_error, code, text} ->
        {:error, "could not refresh your sign-in (#{code}#{text}): run heals login"}

      {:error, text} ->
        {:error, "could not refresh your sign-in (#{text}): run heals login"}
    end
  end

  # --- The device flow --------------------------------------------------------

  defp discover(issuer, ca, deps) do
    url = String.trim_trailing(issuer, "/") <> "/.well-known/openid-configuration"

    with {:ok, doc} <- get(deps, url, ca) do
      cond do
        doc["issuer"] != issuer ->
          {:error,
           "the provider calls itself #{Heals.Text.clean(inspect(doc["issuer"]), 512)}, not #{issuer}"}

        not is_binary(doc["device_authorization_endpoint"]) ->
          {:error, "the provider doesn't offer the device authorization grant"}

        not is_binary(doc["token_endpoint"]) ->
          {:error, "the provider has no token endpoint"}

        true ->
          {:ok, doc}
      end
    end
  end

  defp device(%{"device_code" => dc, "user_code" => uc, "verification_uri" => uri} = d)
       when is_binary(dc) and is_binary(uc) and is_binary(uri) do
    {:ok,
     %{
       device_code: dc,
       user_code: printable(uc, 32),
       uri: printable(d["verification_uri_complete"] || uri, 512),
       interval: bounded(d["interval"], 5, 1, 60),
       expires_in: bounded(d["expires_in"], 600, 10, 3_600)
     }}
  end

  defp device(_d), do: {:error, "the provider's device authorization answer is incomplete"}

  defp bounded(n, _default, low, high) when is_integer(n), do: n |> max(low) |> min(high)
  defp bounded(_n, default, _low, _high), do: default

  # The code and URL are shown on a terminal: no control characters.
  defp printable(text, max),
    do: text |> String.replace(~r/[^\x20-\x7e]/u, "?") |> String.slice(0, max)

  defp tell(device, deps) do
    deps.say.(
      "To sign in, open #{device.uri}\nand enter the code: #{device.user_code}\nWaiting..."
    )

    :ok
  end

  defp poll(endpoint, ca, client_id, device, deps) do
    deadline = deps.now.() + device.expires_in
    poll(endpoint, ca, client_id, device, device.interval, deadline, deps)
  end

  defp poll(endpoint, ca, client_id, device, interval, deadline, deps) do
    if deps.now.() >= deadline do
      {:error, "the code expired before you signed in: run heals login again"}
    else
      deps.sleep.(interval * 1_000)

      case form(deps, endpoint, ca,
             grant_type: "urn:ietf:params:oauth:grant-type:device_code",
             device_code: device.device_code,
             client_id: client_id
           ) do
        {:ok, tokens} ->
          {:ok, tokens}

        {:oauth_error, "authorization_pending", _} ->
          poll(endpoint, ca, client_id, device, interval, deadline, deps)

        {:oauth_error, "slow_down", _} ->
          poll(endpoint, ca, client_id, device, interval + 5, deadline, deps)

        {:oauth_error, "access_denied", _} ->
          {:error, "sign-in was denied"}

        {:oauth_error, "expired_token", _} ->
          {:error, "the code expired before you signed in: run heals login again"}

        {:oauth_error, code, text} ->
          {:error, "the provider refused: #{code}#{text}"}

        {:error, _} = error ->
          error
      end
    end
  end

  # The session from a token answer: the ID token checked as far as a client
  # can (the healer checks the signature), and when it expires.
  defp session(tokens, base, deps) do
    now = deps.now.()
    send = base["send"]

    with {:ok, token} <- need(tokens[send], "the provider sent no #{send}"),
         {:ok, claims} <- id_claims(tokens["id_token"], base, now) do
      exp =
        case claims(token) do
          {:ok, %{"exp" => exp}} when is_integer(exp) -> exp
          _ -> now + bounded(tokens["expires_in"], 300, 30, 86_400)
        end

      {:ok,
       base
       |> Map.delete("nonce")
       |> Map.merge(%{
         send => token,
         "id_token" => tokens["id_token"],
         "refresh_token" => if(is_binary(tokens["refresh_token"]), do: tokens["refresh_token"]),
         "expires_at" => exp,
         "subject" => claims["sub"],
         "email" => claims["email"]
       })
       |> Map.reject(fn {_k, v} -> is_nil(v) end)}
    end
  end

  defp id_claims(nil, %{"send" => "access_token"}, _now), do: {:ok, %{}}
  defp id_claims(nil, _base, _now), do: {:error, "the provider sent no ID token"}

  defp id_claims(id_token, base, now) do
    with {:ok, c} <- claims(id_token) do
      cond do
        c["iss"] != base["issuer"] ->
          {:error, "the ID token is from another issuer"}

        base["client_id"] not in List.wrap(c["aud"]) ->
          {:error, "the ID token is for another client"}

        base["nonce"] && c["nonce"] && c["nonce"] != base["nonce"] ->
          {:error, "the ID token's nonce doesn't match"}

        not is_integer(c["exp"]) or c["exp"] <= now ->
          {:error, "the ID token has expired"}

        true ->
          {:ok, c}
      end
    end
  end

  # A JWT's payload, unverified: only to read who and until when.
  defp claims(jwt) when is_binary(jwt) do
    with [_h, p, _s] <- String.split(jwt, "."),
         {:ok, raw} <- Base.url_decode64(p, padding: false),
         {:ok, %{} = c} <- JSON.decode(raw) do
      {:ok, c}
    else
      _ -> {:error, "the provider's token is not a JWT"}
    end
  end

  defp claims(_jwt), do: {:error, "the provider's token is not a JWT"}

  defp who(s), do: Heals.Text.clean(s["email"] || s["subject"] || "(unknown)", 256)

  # --- HTTP -------------------------------------------------------------------

  defp get(deps, url, ca) do
    case deps.http.(:get, url, [{"accept", "application/json"}], nil, ca: ca, idp: true) do
      {:ok, 200, body} -> decode(body)
      {:ok, status, _body} -> {:error, "the provider answered #{status} for #{url}"}
      {:error, text} -> {:error, text}
    end
  end

  # A form POST (RFC 6749): `{:ok, map}`, `{:oauth_error, code, text}` or
  # `{:error, text}`.
  defp form(_deps, url, _ca, _fields) when not is_binary(url),
    do: {:error, "the provider gave no endpoint for this"}

  defp form(deps, url, ca, fields) do
    body = URI.encode_query(fields)
    headers = [{"accept", "application/json"}]

    case deps.http.(:post, url, headers, body,
           ca: ca,
           idp: true,
           content_type: "application/x-www-form-urlencoded"
         ) do
      {:ok, 200, resp} ->
        decode(resp)

      {:ok, status, resp} ->
        case decode(resp) do
          {:ok, %{"error" => code} = e} when is_binary(code) ->
            {:oauth_error, printable(code, 64), description(e["error_description"])}

          _ ->
            {:error, "the provider answered #{status}"}
        end

      {:error, text} ->
        {:error, text}
    end
  end

  defp description(text) when is_binary(text), do: ": " <> printable(text, 200)
  defp description(_text), do: ""

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, "the provider's answer is not a JSON object"}
    end
  end

  # --- The session file -------------------------------------------------------

  @doc """
  Writes `session` to `file`, mode 0600, so that no one else can ever open
  it: the file is made in a new folder of the same folder that is only the
  owner's (0700) before the file exists, written there, made 0600, and
  renamed over the old one. (Erlang can't give a mode when it creates a
  file, so a file made in place would be readable by others until a
  chmod.) The folder is made (0700) if missing.
  """
  @spec save(String.t(), map()) :: :ok | {:error, String.t()}
  def save(file, session) do
    dir = Path.dirname(file)
    private = Path.join(dir, ".#{Path.basename(file)}.#{random()}")
    tmp = Path.join(private, "session")

    result =
      with :ok <- mkdir(dir),
           :ok <- File.mkdir(private),
           :ok <- File.chmod(private, 0o700),
           :ok <- owner_only(private),
           # Exclusive: never a file (or link) someone else put there.
           :ok <- File.write(tmp, JSON.encode!(session), [:exclusive]),
           :ok <- File.chmod(tmp, 0o600),
           :ok <- File.rename(tmp, file) do
        :ok
      end

    File.rm(tmp)
    File.rmdir(private)

    case result do
      :ok -> :ok
      {:error, why} -> {:error, "can't save the session in #{file}: #{:file.format_error(why)}"}
    end
  end

  defp owner_only(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory, mode: mode}} when Bitwise.band(mode, 0o077) == 0 -> :ok
      {:ok, _} -> {:error, :eperm}
      error -> error
    end
  end

  defp mkdir(dir) do
    if File.dir?(dir) do
      :ok
    else
      with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
    end
  end

  # A session file others may read or write is refused: its tokens may
  # already be someone else's to use.
  defp private_file(path) do
    case File.stat(path) do
      {:ok, %{mode: mode}} when Bitwise.band(mode, 0o077) != 0 ->
        {:error,
         "the session file #{path} can be read by others: chmod 600 it, or run heals login again"}

      _ ->
        :ok
    end
  end

  defp need(value, _text) when is_binary(value) and value != "", do: {:ok, value}
  defp need(_value, text), do: {:error, text}

  defp random, do: :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
end
