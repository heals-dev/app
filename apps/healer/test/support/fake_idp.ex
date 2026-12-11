defmodule Healer.FakeIdP do
  @moduledoc false
  # A local OpenID provider for tests: signing keys it makes itself (RSA,
  # RSA-PSS, ECDSA, Ed25519), discovery, a JWKS it can rotate, and the device
  # authorization grant (RFC 8628). Served by Bandit on a random loopback
  # port, over http or https (a test CA). Test use only.

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  defstruct [:issuer, :agent, :client_id, :port]

  @client_id "heals-cli"

  @doc """
  Starts a provider. Options: `algs:` (keys to make, default `["RS256"]`),
  `tls:` (a `Healer.TestPKI` server keyword list: serve https),
  `discovery_issuer:` (claim another issuer in discovery).
  """
  def start!(opts \\ []) do
    agent =
      start_supervised!(%{
        id: make_ref(),
        start: {Agent, :start_link, [fn -> %{} end]}
      })

    tls = opts[:tls]

    bandit =
      [plug: {__MODULE__.Endpoint, agent}, ip: {127, 0, 0, 1}, port: 0] ++
        if tls,
          do: [scheme: :https, certfile: tls[:certfile], keyfile: tls[:keyfile]],
          else: []

    pid = start_supervised!(%{id: make_ref(), start: {Bandit, :start_link, [bandit]}})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    issuer = "#{if tls, do: "https://localhost", else: "http://127.0.0.1"}:#{port}"

    keys = Enum.with_index(opts[:algs] || ["RS256"], &key(&1, "k#{&2 + 1}"))

    Agent.update(agent, fn _ ->
      %{
        issuer: issuer,
        discovery_issuer: opts[:discovery_issuer] || issuer,
        keys: keys,
        published: Enum.map(keys, & &1.jwk),
        jwks_fetches: 0,
        up: true,
        devices: %{},
        extra_jwks: [],
        jwks_uri: issuer <> "/jwks"
      }
    end)

    %__MODULE__{issuer: issuer, agent: agent, client_id: @client_id, port: port}
  end

  def get(idp, key), do: Agent.get(idp.agent, &Map.fetch!(&1, key))
  def put(idp, key, value), do: Agent.update(idp.agent, &Map.put(&1, key, value))

  @doc "Adds a key (published at once unless `publish: false`) and signs with it from now on."
  def rotate(idp, alg, kid, opts \\ []) do
    k = key(alg, kid)

    Agent.update(idp.agent, fn s ->
      published =
        if Keyword.get(opts, :publish, true), do: s.published ++ [k.jwk], else: s.published

      published =
        if opts[:drop_old], do: Enum.reject(published, &(&1["kid"] != kid)), else: published

      %{s | keys: [k | s.keys], published: published}
    end)

    k
  end

  @doc "A signed ID token for `sub`; `claims` override the defaults; `opts`: `kid:`, `header:`."
  def id_token(idp, sub, claims \\ %{}, opts \\ []) do
    now = System.os_time(:second)

    %{
      "iss" => idp.issuer,
      "aud" => @client_id,
      "sub" => sub,
      "iat" => now,
      "exp" => now + 600
    }
    |> Map.merge(claims)
    |> Map.reject(fn {_k, v} -> v == :drop end)
    |> then(&sign(idp, &1, opts))
  end

  def sign(idp, claims, opts \\ []) do
    keys = get(idp, :keys)
    k = if kid = opts[:kid], do: Enum.find(keys, &(&1.kid == kid)), else: hd(keys)

    header =
      %{"alg" => k.alg, "kid" => k.kid, "typ" => "JWT"}
      |> Map.merge(opts[:header] || %{})
      |> Map.reject(fn {_k, v} -> v == :drop end)

    jws(header, claims, &signature(k, &1))
  end

  @doc "A compact JWS with any header, signed by `fun.(signing_input)`."
  def jws(header, claims, fun) do
    input = b64(Jason.encode!(header)) <> "." <> b64(Jason.encode!(claims))
    input <> "." <> b64(fun.(input))
  end

  def b64(bin), do: Base.url_encode64(bin, padding: false)

  @doc "Approves a pending device code's user code as `sub` (what the person does in the browser)."
  def approve_device(idp, user_code, sub, claims \\ %{}) do
    Agent.update(idp.agent, fn s ->
      {code, d} = Enum.find(s.devices, fn {_c, d} -> d.user_code == user_code end)
      put_in(s.devices[code], %{d | state: {:approved, sub, claims}})
    end)
  end

  # --- Keys -----------------------------------------------------------------

  def key(alg, kid) do
    {priv, jwk} = keypair(alg)
    %{alg: alg, kid: kid, priv: priv, jwk: Map.merge(jwk, %{"kid" => kid, "use" => "sig"})}
  end

  defp keypair(alg) when alg in ~w(RS256 PS256 RS384), do: rsa(2048)
  defp keypair("RSA1024"), do: rsa(1024)
  defp keypair("ES256"), do: ec(:secp256r1, "P-256")
  defp keypair("ES384"), do: ec(:secp384r1, "P-384")
  defp keypair("ES512"), do: ec(:secp521r1, "P-521")

  defp keypair("EdDSA") do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    {priv, %{"kty" => "OKP", "crv" => "Ed25519", "x" => b64(pub)}}
  end

  defp rsa(bits) do
    priv = :public_key.generate_key({:rsa, bits, 65_537})
    n = elem(priv, 2)
    e = elem(priv, 3)

    {priv,
     %{
       "kty" => "RSA",
       "n" => b64(:binary.encode_unsigned(n)),
       "e" => b64(:binary.encode_unsigned(e))
     }}
  end

  defp ec(curve, crv) do
    {<<4, xy::binary>>, priv} = :crypto.generate_key(:ecdh, curve)
    half = div(byte_size(xy), 2)
    <<x::binary-size(^half), y::binary-size(^half)>> = xy
    {{priv, curve, half}, %{"kty" => "EC", "crv" => crv, "x" => b64(x), "y" => b64(y)}}
  end

  def signature(%{alg: "RS256", priv: priv}, input), do: :public_key.sign(input, :sha256, priv)
  def signature(%{alg: "RS384", priv: priv}, input), do: :public_key.sign(input, :sha384, priv)
  def signature(%{alg: "RSA1024", priv: priv}, input), do: :public_key.sign(input, :sha256, priv)

  def signature(%{alg: "PS256", priv: priv}, input),
    do:
      :public_key.sign(input, :sha256, priv,
        rsa_padding: :rsa_pkcs1_pss_padding,
        rsa_pss_saltlen: 32,
        rsa_mgf1_md: :sha256
      )

  def signature(%{alg: "EdDSA", priv: priv}, input),
    do: :crypto.sign(:eddsa, :none, input, [priv, :ed25519])

  def signature(%{alg: "ES" <> bits, priv: {priv, curve, size}}, input) do
    hash = %{"256" => :sha256, "384" => :sha384, "512" => :sha512}[bits]
    der = :crypto.sign(:ecdsa, hash, input, [priv, curve])
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    <<r::unsigned-size(size)-unit(8), s::unsigned-size(size)-unit(8)>>
  end

  defmodule Endpoint do
    @moduledoc false
    # Discovery, JWKS, device authorization and the token endpoint.
    import Elixir.Plug.Conn

    alias Healer.FakeIdP

    def init(agent), do: agent

    def call(conn, agent) do
      s = Agent.get(agent, & &1)
      idp = %FakeIdP{issuer: s.issuer, agent: agent, client_id: "heals-cli"}

      if s.up,
        do: route(conn, conn.method, conn.path_info, s, idp),
        else: send_resp(conn, 503, "")
    end

    defp route(conn, "GET", [".well-known", "openid-configuration"], s, _idp) do
      json(conn, 200, %{
        issuer: s.discovery_issuer,
        jwks_uri: s.jwks_uri,
        device_authorization_endpoint: s.issuer <> "/device",
        token_endpoint: s.issuer <> "/token",
        id_token_signing_alg_values_supported: Enum.map(s.keys, & &1.alg)
      })
    end

    defp route(conn, "GET", ["jwks"], s, idp) do
      FakeIdP.put(idp, :jwks_fetches, s.jwks_fetches + 1)
      json(conn, 200, %{keys: s.published ++ s.extra_jwks})
    end

    defp route(conn, "POST", ["device"], _s, idp) do
      {:ok, body, conn} = read_body(conn)
      form = URI.decode_query(body)
      code = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
      user_code = "WDJB-MJHT"

      Agent.update(idp.agent, fn s ->
        put_in(s.devices[code], %{
          user_code: user_code,
          client_id: form["client_id"],
          scope: form["scope"],
          state: :pending
        })
      end)

      json(conn, 200, %{
        device_code: code,
        user_code: user_code,
        verification_uri: idp.issuer <> "/activate",
        verification_uri_complete: idp.issuer <> "/activate?user_code=" <> user_code,
        expires_in: 600,
        interval: 1
      })
    end

    defp route(conn, "POST", ["token"], s, idp) do
      {:ok, body, conn} = read_body(conn)
      form = URI.decode_query(body)

      case {form["grant_type"], s.devices[form["device_code"]]} do
        {"urn:ietf:params:oauth:grant-type:device_code", %{state: :pending}} ->
          json(conn, 400, %{error: "authorization_pending"})

        {"urn:ietf:params:oauth:grant-type:device_code", %{state: {:approved, sub, claims}}} ->
          tokens(conn, idp, sub, claims)

        {"refresh_token", _} ->
          case String.split(form["refresh_token"] || "", ":", parts: 2) do
            ["rt", sub] -> tokens(conn, idp, sub, %{})
            _ -> json(conn, 400, %{error: "invalid_grant"})
          end

        _ ->
          json(conn, 400, %{error: "invalid_grant"})
      end
    end

    defp route(conn, _method, _path, _s, _idp), do: send_resp(conn, 404, "")

    defp tokens(conn, idp, sub, claims) do
      json(conn, 200, %{
        token_type: "Bearer",
        id_token: FakeIdP.id_token(idp, sub, claims),
        access_token: "at-" <> sub,
        refresh_token: "rt:" <> sub,
        expires_in: 600
      })
    end

    defp json(conn, status, body) do
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
    end
  end
end
