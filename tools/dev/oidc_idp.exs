# A tiny OpenID provider for tools/dev/oidc-demo.sh. DEV ONLY: it signs in
# anyone who asks, with no password.
#
#   cd apps/healer && mix run --no-start ../../tools/dev/oidc_idp.exs \
#     --port 7492 --cert ../../tools/dev/certs/healer.crt --key ../../tools/dev/certs/healer.key
#
# Serves https://localhost:<port> (the dev certificate):
#
#   GET  /.well-known/openid-configuration   discovery
#   GET  /jwks                               its one ES256 key, made at start
#   POST /device                             device authorization (RFC 8628)
#   POST /token                              device_code and refresh_token grants
#   POST /activate  user_code=...&user=...   what the person does in the browser:
#                                            approve the code as <user>
#
# ID tokens: sub <user>, email <user>@example.com (verified), groups
# ["oncall"], 10 minutes. Refresh tokens are "<random>" mapped to the user.

{opts, _, _} =
  OptionParser.parse(System.argv(), strict: [port: :integer, cert: :string, key: :string])

port = opts[:port] || 7492
issuer = "https://localhost:#{port}"
{:ok, _} = Application.ensure_all_started(:bandit)

defmodule DevIdP do
  import Plug.Conn

  @client "heals-cli"

  def init(state), do: state

  def call(conn, state) do
    {:ok, body, conn} = read_body(conn)
    form = URI.decode_query(body)
    route(conn, conn.method, conn.path_info, form, state)
  end

  defp route(conn, "GET", [".well-known", "openid-configuration"], _f, %{issuer: iss}) do
    json(conn, 200, %{
      issuer: iss,
      jwks_uri: iss <> "/jwks",
      device_authorization_endpoint: iss <> "/device",
      token_endpoint: iss <> "/token",
      grant_types_supported: ["urn:ietf:params:oauth:grant-type:device_code", "refresh_token"],
      id_token_signing_alg_values_supported: ["ES256"],
      subject_types_supported: ["public"],
      response_types_supported: ["code"]
    })
  end

  defp route(conn, "GET", ["jwks"], _f, s), do: json(conn, 200, %{keys: [s.jwk]})

  defp route(conn, "POST", ["device"], f, s) do
    code = random()
    user_code = for(_ <- 1..8, into: "", do: <<Enum.random(~c"BCDFGHJKLMNPQRSTVWXZ")>>)
    user_code = String.slice(user_code, 0, 4) <> "-" <> String.slice(user_code, 4, 4)
    put(s, {:device, code}, %{user_code: user_code, client: f["client_id"], nonce: f["nonce"], user: nil})
    put(s, {:user_code, user_code}, code)
    log("device code for #{f["client_id"]}: user code #{user_code}")

    json(conn, 200, %{
      device_code: code,
      user_code: user_code,
      verification_uri: s.issuer <> "/activate",
      verification_uri_complete: s.issuer <> "/activate?user_code=" <> user_code,
      expires_in: 300,
      interval: 1
    })
  end

  defp route(conn, "POST", ["activate"], f, s) do
    with code when is_binary(code) <- get(s, {:user_code, f["user_code"]}),
         user when is_binary(user) and user != "" <- f["user"] do
      put(s, {:device, code}, %{get(s, {:device, code}) | user: user})
      log("#{user} approved user code #{f["user_code"]}")
      send_resp(conn, 200, "Signed in as #{user}. You can close this page.\n")
    else
      _ -> send_resp(conn, 400, "unknown code\n")
    end
  end

  defp route(conn, "POST", ["token"], f, s) do
    case f["grant_type"] do
      "urn:ietf:params:oauth:grant-type:device_code" ->
        case get(s, {:device, f["device_code"]}) do
          nil -> json(conn, 400, %{error: "invalid_grant"})
          %{user: nil} -> json(conn, 400, %{error: "authorization_pending"})
          %{user: user, nonce: nonce} -> tokens(conn, s, user, nonce)
        end

      "refresh_token" ->
        case get(s, {:refresh, f["refresh_token"]}) do
          nil -> json(conn, 400, %{error: "invalid_grant"})
          user -> tokens(conn, s, user, nil)
        end

      _ ->
        json(conn, 400, %{error: "unsupported_grant_type"})
    end
  end

  defp route(conn, _m, _p, _f, _s), do: send_resp(conn, 404, "")

  defp tokens(conn, s, user, nonce) do
    now = System.os_time(:second)

    claims =
      %{
        iss: s.issuer,
        aud: @client,
        sub: user,
        email: "#{user}@example.com",
        email_verified: true,
        groups: ["oncall"],
        iat: now,
        exp: now + 600
      }
      |> then(&if(nonce, do: Map.put(&1, :nonce, nonce), else: &1))

    refresh = random()
    put(s, {:refresh, refresh}, user)
    log("issued an ID token for #{user}")

    json(conn, 200, %{
      token_type: "Bearer",
      id_token: sign(s, claims),
      access_token: random(),
      refresh_token: refresh,
      expires_in: 600
    })
  end

  defp sign(s, claims) do
    b64 = &Base.url_encode64(&1, padding: false)
    input = b64.(JSON.encode!(%{alg: "ES256", typ: "JWT", kid: s.jwk["kid"]})) <> "." <> b64.(JSON.encode!(claims))
    der = :crypto.sign(:ecdsa, :sha256, input, [s.priv, :secp256r1])
    {:"ECDSA-Sig-Value", r, sv} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    input <> "." <> b64.(<<r::unsigned-size(256), sv::unsigned-size(256)>>)
  end

  defp put(s, k, v), do: :ets.insert(s.table, {k, v})

  defp get(s, k) do
    case :ets.lookup(s.table, k) do
      [{_, v}] -> v
      [] -> nil
    end
  end

  defp random, do: :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
  defp log(text), do: IO.puts("idp: #{text}")

  defp json(conn, status, body),
    do: conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(body))
end

{<<4, x::binary-size(32), y::binary-size(32)>>, priv} = :crypto.generate_key(:ecdh, :secp256r1)
b64 = &Base.url_encode64(&1, padding: false)
kid = "dev-" <> (:crypto.hash(:sha256, x <> y) |> binary_part(0, 6) |> Base.encode16(case: :lower))
jwk = %{"kty" => "EC", "crv" => "P-256", "x" => b64.(x), "y" => b64.(y), "kid" => kid, "use" => "sig", "alg" => "ES256"}
table = :ets.new(:dev_idp, [:public, :set])
state = %{issuer: issuer, jwk: jwk, priv: priv, table: table}

{:ok, _} =
  Bandit.start_link(
    plug: {DevIdP, state},
    scheme: :https,
    ip: {127, 0, 0, 1},
    port: port,
    certfile: opts[:cert],
    keyfile: opts[:key]
  )

IO.puts("idp: #{issuer} (key #{kid})")
Process.sleep(:infinity)
