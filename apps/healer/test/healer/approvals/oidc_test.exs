defmodule Healer.Approvals.OIDCTest do
  @moduledoc """
  OIDC sign-in for approvers against a local fake provider
  (`Healer.FakeIdP`): signatures, claims, key rotation, mapping to
  approvers, group roles, and the API with a device-flow token.
  """
  use Healer.DataCase, async: false

  import Plug.Test
  import Plug.Conn
  import Healer.ApprovalFixtures
  import Ecto.Query

  alias Healer.Approvals.{Approvers, CLI, OIDC, Router}
  alias Healer.Approvals.OIDC.{HTTP, JWT, Keys}
  alias Healer.FakeIdP
  alias Healer.Healing.IntentEntry
  alias Healer.Ingest.Throttle
  alias Healer.TestRemedies

  @moduletag :capture_log

  setup do
    approvals = Application.get_env(:healer, :approvals)
    Keys.reset()
    Throttle.reset()

    on_exit(fn ->
      Application.put_env(:healer, :approvals, approvals)
      Keys.reset()
      Throttle.reset()
    end)

    :ok
  end

  # Turns OIDC on for `idp`, with provider options and global oidc options.
  defp configure(idp, provider \\ [], global \\ []) do
    approvals = Application.get_env(:healer, :approvals)

    oidc =
      Keyword.merge(
        [
          jwks_min_refresh_ms: 0,
          providers: [[issuer: idp.issuer, client_id: idp.client_id] ++ provider]
        ],
        global
      )

    Application.put_env(
      :healer,
      :approvals,
      Keyword.merge(approvals,
        identities: [Approvers.Token, OIDC],
        oidc: Keyword.merge(approvals[:oidc] || [], oidc)
      )
    )
  end

  # The approver's last revocation (and its credentials'), moved `s`
  # seconds into the past, so a token issued now is newer than it by more
  # than the clock skew.
  defp revoked_ago(id, s) do
    import Ecto.Query
    at = DateTime.add(DateTime.utc_now(), -s, :second)

    Repo.update_all(from(a in Healer.Approvals.Approver, where: a.id == ^id),
      set: [not_before: at]
    )

    Repo.update_all(
      from(c in Healer.Approvals.Credential,
        where: c.approver_id == ^id and not is_nil(c.not_before)
      ),
      set: [not_before: at]
    )
  end

  defp issued(seconds_ago), do: %{"iat" => System.os_time(:second) - seconds_ago}

  defp linked(idp, id, sub, roles \\ ["*=approve"]) do
    approver!(id, roles)
    {:ok, _} = Approvers.link_oidc(id, by: "test", issuer: idp.issuer, subject: sub)
    :ok
  end

  describe "JWT" do
    test "verifies every supported algorithm and refuses a changed token" do
      for alg <- ~w(RS256 RS384 PS256 ES256 ES384 ES512 EdDSA) do
        k = FakeIdP.key(alg, "k")
        token = sign_with(k, %{"sub" => "x"})
        {:ok, d} = JWT.decode(token)
        assert JWT.verify(d, k.jwk), alg

        # Another key of the same kind, a changed payload, a changed signature.
        refute JWT.verify(d, FakeIdP.key(alg, "other").jwk), alg
        [h, _p, s] = String.split(token, ".")
        {:ok, changed} = JWT.decode(h <> "." <> FakeIdP.b64(~s({"sub":"y"})) <> "." <> s)
        refute JWT.verify(changed, k.jwk), alg
        refute JWT.verify(%{d | signature: d.signature <> <<0>>}, k.jwk), alg
      end

      assert "EdDSA" in JWT.algorithms() and "RS256" in JWT.algorithms()
    end

    test "refuses none, HS*, keys in the header, and malformed tokens" do
      claims = %{"sub" => "x"}

      for alg <- ~w(none HS256 HS384 HS512 RS1 foo) do
        token = FakeIdP.jws(%{"alg" => alg}, claims, fn _ -> "sig" end)
        assert {:error, :unsupported_alg} = JWT.decode(token), alg
      end

      # alg none with an empty signature is not even a JWS.
      assert {:error, :malformed} =
               JWT.decode(FakeIdP.jws(%{"alg" => "none"}, claims, fn _ -> "" end))

      for h <- ~w(crit jku jwk x5u x5c) do
        token = FakeIdP.jws(%{"alg" => "RS256", h => "x"}, claims, fn _ -> "sig" end)
        assert {:error, :forbidden_header} = JWT.decode(token), h
      end

      for bad <- [
            nil,
            "",
            "a.b",
            "a.b.c.d",
            "e30=.e30.c2ln",
            "e30.W10.c2ln",
            "!!.e30.c2ln",
            String.duplicate("a", 20_000)
          ] do
        assert {:error, :malformed} = JWT.decode(bad), inspect(bad)
      end

      refute JWT.verify(%{}, %{})
    end

    test "an HMAC made with the public key is refused" do
      k = FakeIdP.key("RS256", "k")
      secret = Jason.encode!(k.jwk)

      token =
        FakeIdP.jws(
          %{"alg" => "HS256", "kid" => "k"},
          %{},
          &:crypto.mac(:hmac, :sha256, secret, &1)
        )

      assert {:error, :unsupported_alg} = JWT.decode(token)
    end

    test "a key must fit the algorithm" do
      rsa = FakeIdP.key("RS256", "r").jwk
      ec = FakeIdP.key("ES256", "e").jwk
      ed = FakeIdP.key("EdDSA", "d").jwk
      assert JWT.fits?(rsa, "RS256") and JWT.fits?(rsa, "PS512")
      refute JWT.fits?(rsa, "ES256")
      refute JWT.fits?(ec, "ES384")
      refute JWT.fits?(ec, "RS256")
      refute JWT.fits?(ed, "ES256")
      refute JWT.fits?(Map.put(rsa, "alg", "RS512"), "RS256")
      refute JWT.fits?(Map.put(rsa, "use", "enc"), "RS256")
      assert JWT.fits?(Map.put(rsa, "key_ops", ["verify"]), "RS256")
      refute JWT.fits?(Map.put(rsa, "key_ops", ["encrypt"]), "RS256")
      refute JWT.fits?(Map.put(rsa, "key_ops", "verify"), "RS256")
      refute JWT.fits?(Map.put(ec, "x", "AAAA"), "ES256")
      refute JWT.fits?(Map.put(ed, "crv", "X25519"), "EdDSA")
      refute JWT.fits?(Map.put(rsa, "n", "!!"), "RS256")
      refute JWT.fits?(Map.put(rsa, "e", FakeIdP.b64(<<2>>)), "RS256")
      refute JWT.fits?(rsa, "HS256")
      refute JWT.fits?(nil, "RS256")
      # RSA keys under 2048 bits are refused.
      refute JWT.fits?(FakeIdP.key("RSA1024", "small").jwk, "RS256")
    end

    test "an ECDSA signature of the wrong size or with zero parts fails" do
      k = FakeIdP.key("ES256", "k")
      {:ok, d} = JWT.decode(sign_with(k, %{}))
      refute JWT.verify(%{d | signature: binary_part(d.signature, 0, 63)}, k.jwk)
      refute JWT.verify(%{d | signature: <<0::512>>}, k.jwk)
    end
  end

  defp sign_with(k, claims),
    do: FakeIdP.jws(%{"alg" => k.alg, "kid" => k.kid}, claims, &FakeIdP.signature(k, &1))

  describe "tokens from a provider" do
    test "a signed ID token for a linked subject signs in" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u-alice")

      # One token for both: two minted a second apart differ in iat, exp
      # and credential.
      token = FakeIdP.id_token(idp, "u-alice")
      assert {:ok, %{id: "alice"}, auth} = OIDC.verify(token)

      assert %{method: "oidc", issuer: issuer, subject: "u-alice", via: "subject"} = auth
      assert issuer == idp.issuer

      assert {:ok, %{id: "alice"}, ^auth} = Approvers.authenticate(token)

      # Keys are cached: one JWKS fetch for both.
      assert FakeIdP.get(idp, :jwks_fetches) == 1
    end

    test "every algorithm the provider signs with" do
      idp = FakeIdP.start!(algs: ~w(ES256 ES384 EdDSA PS256))
      configure(idp)
      :ok = linked(idp, "alice", "u")

      for kid <- ~w(k1 k2 k3 k4) do
        assert {:ok, %{id: "alice"}, _} = OIDC.verify(FakeIdP.id_token(idp, "u", %{}, kid: kid)),
               kid
      end
    end

    test "wrong audience, issuer, azp, type; expired, early, too old; bad subject" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u")
      now = System.os_time(:second)
      bad = &OIDC.verify(FakeIdP.id_token(idp, "u", &1))

      assert {:error, :wrong_audience} = bad.(%{"aud" => "someone-else"})
      assert {:error, :wrong_audience} = bad.(%{"aud" => ["a", "b"]})
      assert {:ok, _, _} = bad.(%{"aud" => ["other", idp.client_id], "azp" => idp.client_id})
      assert {:error, :wrong_azp} = bad.(%{"aud" => [idp.client_id], "azp" => "other"})
      # Another client's token that also names this one, without azp.
      assert {:error, :untrusted_audience} = bad.(%{"aud" => ["other", idp.client_id]})
      assert {:error, :untrusted_audience} = bad.(%{"aud" => [idp.client_id, 5]})
      assert {:ok, _, _} = bad.(%{"aud" => [idp.client_id]})
      assert {:ok, _, _} = bad.(%{"aud" => idp.client_id, "azp" => idp.client_id})

      # An access token's claims on a token taken as an ID token.
      for claim <- ~w(scp appid cid) do
        assert {:error, :access_token_claims} = bad.(%{claim => "x"}), claim
      end

      assert {:error, :unknown_issuer} = bad.(%{"iss" => "https://evil.example"})
      assert {:error, :no_issuer} = bad.(%{"iss" => :drop})
      assert {:error, :expired} = bad.(%{"exp" => now - 61})
      assert {:ok, _, _} = bad.(%{"exp" => now - 30})
      assert {:error, :bad_exp} = bad.(%{"exp" => :drop})
      assert {:error, :bad_exp} = bad.(%{"exp" => "soon"})
      assert {:error, :not_yet_valid} = bad.(%{"nbf" => now + 120})
      assert {:error, :bad_nbf} = bad.(%{"nbf" => "now"})
      assert {:error, :issued_in_the_future} = bad.(%{"iat" => now + 120})
      assert {:error, :too_old} = bad.(%{"iat" => now - 3_700, "exp" => now + 600})
      assert {:error, :bad_iat} = bad.(%{"iat" => :drop})
      assert {:ok, _, _} = bad.(%{"iat" => now + 0.5, "exp" => now + 600.5})
      assert {:error, :bad_subject} = bad.(%{"sub" => ""})
      assert {:error, :bad_subject} = bad.(%{"sub" => 42})

      assert {:error, :token_type} =
               OIDC.verify(FakeIdP.id_token(idp, "u", %{}, header: %{"typ" => "at+jwt"}))

      assert {:error, :token_type} =
               OIDC.verify(FakeIdP.id_token(idp, "u", %{}, header: %{"typ" => "weird"}))

      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u", %{}, header: %{"typ" => :drop}))

      # authenticate/1 says only :error, and a personal token's shape is not a JWT.
      assert :error = OIDC.authenticate(FakeIdP.id_token(idp, "u", %{"aud" => "x"}))
      assert :error = OIDC.authenticate("heals_" <> String.duplicate("0", 24) <> "_x")
      assert {:error, :not_a_jwt} = OIDC.verify("heals_nope")
    end

    test "a token signed by a key the issuer doesn't publish, or with no kid" do
      idp = FakeIdP.start!(algs: ["RS256", "ES256"])
      configure(idp)
      :ok = linked(idp, "alice", "u")

      FakeIdP.rotate(idp, "RS256", "rogue", publish: false)
      assert {:error, :unknown_key} = OIDC.verify(FakeIdP.id_token(idp, "u", %{}, kid: "rogue"))

      # Without a kid: fine only while exactly one published key fits.
      assert {:ok, _, _} =
               OIDC.verify(FakeIdP.id_token(idp, "u", %{}, kid: "k2", header: %{"kid" => :drop}))

      FakeIdP.rotate(idp, "ES256", "k3")
      Keys.reset()

      assert {:error, :unknown_key} =
               OIDC.verify(FakeIdP.id_token(idp, "u", %{}, kid: "k2", header: %{"kid" => :drop}))

      # A kid that names a key of another kind.
      assert {:error, :key_does_not_fit} =
               OIDC.verify(FakeIdP.id_token(idp, "u", %{}, kid: "k1", header: %{"kid" => "k2"}))

      assert {:error, :bad_kid} =
               OIDC.verify(FakeIdP.id_token(idp, "u", %{}, header: %{"kid" => 7}))

      # A signature by the right kid's alg but another key.
      [h, p, _s] = String.split(FakeIdP.id_token(idp, "u", %{}, kid: "k1"), ".")
      [_, _, s2] = String.split(FakeIdP.id_token(idp, "u", %{"sub" => "v"}, kid: "k1"), ".")
      assert {:error, :bad_signature} = OIDC.verify(Enum.join([h, p, s2], "."))
    end

    test "alg none and HS256 are refused even with a matching kid" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u")
      now = System.os_time(:second)

      body = %{
        "iss" => idp.issuer,
        "aud" => idp.client_id,
        "sub" => "u",
        "iat" => now,
        "exp" => now + 60
      }

      [jwk] = FakeIdP.get(idp, :published)

      hs =
        FakeIdP.jws(
          %{"alg" => "HS256", "kid" => "k1"},
          body,
          &:crypto.mac(:hmac, :sha256, jwk["n"], &1)
        )

      none = FakeIdP.jws(%{"alg" => "none", "kid" => "k1"}, body, fn _ -> "x" end)
      assert {:error, :unsupported_alg} = OIDC.verify(hs)
      assert {:error, :unsupported_alg} = OIDC.verify(none)

      assert {:error, :not_a_jwt} =
               OIDC.verify(FakeIdP.jws(%{"alg" => "none"}, body, fn _ -> "" end))
    end

    test "a provider may narrow the algorithms" do
      idp = FakeIdP.start!(algs: ["ES256"])
      configure(idp, algs: ["EdDSA"])
      :ok = linked(idp, "alice", "u")
      assert {:error, :alg_not_allowed} = OIDC.verify(FakeIdP.id_token(idp, "u"))
    end

    test "kid rotation: a new key is fetched once, made-up kids don't hammer the issuer" do
      idp = FakeIdP.start!()
      configure(idp, [], jwks_min_refresh_ms: 60_000)
      :ok = linked(idp, "alice", "u")

      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u"))
      assert FakeIdP.get(idp, :jwks_fetches) == 1

      # The issuer rotates within the minimum interval: the new kid waits.
      FakeIdP.rotate(idp, "ES256", "k2", drop_old: true)
      assert {:error, :unknown_key} = OIDC.verify(FakeIdP.id_token(idp, "u", %{}, kid: "k2"))

      for _ <- 1..5,
          do:
            OIDC.verify(FakeIdP.id_token(idp, "u", %{}, kid: "k2", header: %{"kid" => "made-up"}))

      assert FakeIdP.get(idp, :jwks_fetches) == 1

      # Past the interval, one fetch picks the new key up; the old one is gone.
      configure(idp, [], jwks_min_refresh_ms: 0)
      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u", %{}, kid: "k2"))
      assert FakeIdP.get(idp, :jwks_fetches) == 2
      assert {:error, _} = OIDC.verify(FakeIdP.id_token(idp, "u", %{}, kid: "k1"))
    end

    test "keys are read again after their time to live, and kept a while when the issuer is down" do
      idp = FakeIdP.start!()
      configure(idp, [], jwks_ttl_ms: 0)
      :ok = linked(idp, "alice", "u")

      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u"))
      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u"))
      assert FakeIdP.get(idp, :jwks_fetches) == 2

      FakeIdP.put(idp, :up, false)
      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u"))

      configure(idp, [], jwks_ttl_ms: 0, jwks_max_stale_ms: 0)
      assert {:error, {:status, 503}} = OIDC.verify(FakeIdP.id_token(idp, "u"))

      Keys.reset()
      assert {:error, {:status, 503}} = OIDC.verify(FakeIdP.id_token(idp, "u"))
    end

    test "a slow issuer delays only its own callers, not another issuer's" do
      # An issuer that takes connections and never answers.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      on_exit(fn -> :gen_tcp.close(listen) end)
      slow = %{issuer: "http://127.0.0.1:#{port}"}

      idp = FakeIdP.start!()
      configure(idp, [], http_timeout_ms: 1_500)
      :ok = linked(idp, "alice", "u")

      waiting = Task.async(fn -> Keys.key(slow, "k", "RS256") end)
      Process.sleep(100)

      {us, result} = :timer.tc(fn -> OIDC.verify(FakeIdP.id_token(idp, "u")) end)
      assert {:ok, %{id: "alice"}, _} = result
      assert us < 1_000_000, "waited #{div(us, 1000)} ms behind the slow issuer"

      # The slow one ends within its deadline, as an error, not an exit.
      assert {:error, _} = Task.await(waiting, 5_000)
    end

    test "discovery must name the configured issuer; the JWKS is bounded" do
      idp = FakeIdP.start!(discovery_issuer: "https://someone-else.example")
      configure(idp)
      :ok = linked(idp, "alice", "u")
      assert {:error, :issuer_mismatch} = OIDC.verify(FakeIdP.id_token(idp, "u"))

      idp2 = FakeIdP.start!()
      configure(idp2, [], max_keys: 3)
      :ok = linked(idp2, "bob", "u")
      FakeIdP.put(idp2, :extra_jwks, for(i <- 1..3, do: %{"kty" => "RSA", "kid" => "x#{i}"}))
      assert {:error, :too_many_keys} = OIDC.verify(FakeIdP.id_token(idp2, "u"))
    end

    test "https with a pinned CA; another CA is refused" do
      pki =
        Healer.TestPKI.ca(
          Path.join(System.tmp_dir!(), "oidc-#{System.unique_integer([:positive])}")
        )

      other =
        Healer.TestPKI.ca(
          Path.join(System.tmp_dir!(), "oidc-#{System.unique_integer([:positive])}")
        )

      idp = FakeIdP.start!(tls: pki.server)
      assert idp.issuer =~ "https://localhost:"

      configure(idp, ca_file: pki.cacertfile)
      :ok = linked(idp, "alice", "u")
      assert {:ok, %{id: "alice"}, _} = OIDC.verify(FakeIdP.id_token(idp, "u"))

      Keys.reset()
      configure(idp, ca_file: other.cacertfile)
      assert {:error, _} = OIDC.verify(FakeIdP.id_token(idp, "u"))

      # An https issuer's JWKS must be https too.
      Keys.reset()
      configure(idp, ca_file: pki.cacertfile)
      FakeIdP.put(idp, :jwks_uri, "http://127.0.0.1:1/jwks")
      assert {:error, :insecure_jwks_uri} = OIDC.verify(FakeIdP.id_token(idp, "u"))
    end
  end

  describe "mapping to approvers" do
    test "an unknown subject, a disabled approver and a revoked link are refused" do
      idp = FakeIdP.start!()
      configure(idp)
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "nobody"))

      :ok = linked(idp, "alice", "u")
      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u"))

      # A personal token for alice doesn't revoke her link.
      {:ok, _} = Approvers.issue_token("alice", by: "test")
      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u"))

      before = FakeIdP.id_token(idp, "u", issued(300))
      :ok = Approvers.revoke("alice", by: "test")
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "u"))
      revoked_ago("alice", 120)

      # Linked again (the same row): a token issued before the revocation
      # stays refused, and so does one issued within the clock skew (60 s)
      # after it, which a provider clock running ahead could have dated
      # so; a later one works. Then disabled.
      {:ok, _} = Approvers.link_oidc("alice", by: "test", issuer: idp.issuer, subject: "u")
      assert {:error, :unknown_subject} = OIDC.verify(before)
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "u", issued(90)))
      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u", issued(30)))
      :ok = Approvers.disable("alice", by: "test")
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "u"))
    end

    test "a sign-in from before a revocation ends there, also for an answer checked later" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u")
      {:ok, _, auth} = OIDC.verify(FakeIdP.id_token(idp, "u"))
      assert %{id: "alice"} = Approvers.current("alice", auth)

      :ok = Approvers.revoke("alice", by: "test")
      {:ok, _} = Approvers.link_oidc("alice", by: "test", issuer: idp.issuer, subject: "u")
      approver!("alice")
      assert nil == Approvers.current("alice", auth)
      assert nil == Approvers.current("alice", Map.delete(auth, :issued_at))

      # Issued within the clock skew after the revocation: still refused.
      assert nil == Approvers.current("alice", %{auth | issued_at: System.os_time(:second) + 30})

      revoked_ago("alice", 120)
      {:ok, _, later} = OIDC.verify(FakeIdP.id_token(idp, "u"))
      assert %{id: "alice"} = Approvers.current("alice", later)
    end

    test "email: off by default; only a verified address in an allowed domain" do
      idp = FakeIdP.start!()
      configure(idp)
      approver!("alice@example.com")
      approver!("kim@example.com")
      verified = %{"email" => "Alice@Example.com", "email_verified" => true}
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "u", verified))

      configure(idp, map_by: [:subject, :email], email_domains: ["Example.com"])

      assert {:ok, %{id: "alice@example.com"},
              %{via: "email", credential: "email:alice@example.com"}} =
               OIDC.verify(FakeIdP.id_token(idp, "u", verified))

      for claims <- [
            %{"email" => "alice@example.com"},
            %{"email" => "alice@example.com", "email_verified" => "true"},
            %{"email" => "alice@example.com", "email_verified" => false},
            %{"email" => "alice@evil.example", "email_verified" => true},
            %{"email" => "not an address", "email_verified" => true},
            # U+212A KELVIN SIGN: a different address, which Unicode case
            # folding would turn into "k".
            %{"email" => "\u212Aim@example.com", "email_verified" => true},
            %{"email" => "\u212A" <> "ALICE@example.com", "email_verified" => true},
            %{"email" => "nobody@example.com", "email_verified" => true}
          ] do
        assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "u", claims)),
               inspect(claims)
      end

      # revoke stops sign-in by email too (there is no link to revoke), until
      # the approver is saved again; disable stops it as well. A token from
      # before the revocation never works again.
      before = FakeIdP.id_token(idp, "u", Map.merge(verified, issued(300)))
      :ok = Approvers.revoke("alice@example.com", by: "test")
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "u", verified))
      {:ok, _} = Approvers.issue_token("alice@example.com", by: "test")
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "u", verified))
      approver!("alice@example.com")
      assert {:error, :unknown_subject} = OIDC.verify(before)
      revoked_ago("alice@example.com", 120)
      assert {:error, :unknown_subject} = OIDC.verify(before)
      soon = Map.merge(verified, issued(90))
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "u", soon))

      assert {:ok, %{id: "alice@example.com"}, _} =
               OIDC.verify(FakeIdP.id_token(idp, "u", verified))

      :ok = Approvers.disable("alice@example.com", by: "test")
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "u", verified))

      # A subject link wins over the address.
      :ok = linked(idp, "carol", "u")

      assert {:ok, %{id: "carol"}, %{via: "subject"}} =
               OIDC.verify(FakeIdP.id_token(idp, "u", verified))
    end

    test "group roles: off by default, then added for that request only" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u", ["*=deny"])
      groups = %{"groups" => ["oncall-checkout", "staff"]}

      assert {:ok, a, _} = OIDC.verify(FakeIdP.id_token(idp, "u", groups))
      assert a.roles == [%{"scope" => "*", "role" => "deny"}]
      refute Approvers.may?(a, :approve, "checkout")

      configure(idp,
        group_roles: [{"oncall-checkout", ["checkout/*=approve"]}, {"admins", ["*=kill_switch"]}]
      )

      assert {:ok, a, _} = OIDC.verify(FakeIdP.id_token(idp, "u", groups))
      assert Approvers.may?(a, :approve, "checkout/prod")
      refute Approvers.may?(a, :approve, "payments")
      refute Approvers.kill_switch?(a)

      # Stored roles are unchanged; no group claim, or a bad one, adds nothing.
      assert Approvers.get("alice").roles == [%{"scope" => "*", "role" => "deny"}]

      assert {:ok, a, _} =
               OIDC.verify(FakeIdP.id_token(idp, "u", %{"groups" => "oncall-checkout"}))

      refute Approvers.may?(a, :approve, "checkout")

      # A group never makes someone an approver.
      assert {:error, :unknown_subject} = OIDC.verify(FakeIdP.id_token(idp, "stranger", groups))

      configure(idp,
        group_roles: [{"oncall-checkout", ["checkout=approve"]}],
        groups_claim: "roles"
      )

      assert {:ok, a, _} =
               OIDC.verify(FakeIdP.id_token(idp, "u", %{"roles" => ["oncall-checkout"]}))

      assert Approvers.may?(a, :approve, "checkout")
    end

    test "group roles still count when the decision re-reads the approver", %{patient: p} do
      idp = FakeIdP.start!()
      configure(idp, group_roles: [{"oncall", ["#{p}=approve"]}])
      :ok = linked(idp, "alice", "u", ["*=deny"])
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Risky)
      plain = FakeIdP.id_token(idp, "u")
      oncall = FakeIdP.id_token(idp, "u", %{"groups" => ["oncall"]})

      assert %{status: 403} =
               call(:post, "/v1/approvals/#{r.id}/approve", plain, %{steps_hash: r.steps_hash})

      assert %{status: 200} =
               call(:post, "/v1/approvals/#{r.id}/approve", oncall, %{steps_hash: r.steps_hash})

      assert Repo.get!(Healer.Healing.Treatment, t.id).state != "awaiting_approval"
    end

    test "group roles end with the token, also for a body that arrives later" do
      idp = FakeIdP.start!()
      configure(idp, group_roles: [{"admins", ["*=kill_switch"]}])
      :ok = linked(idp, "alice", "u", ["*=deny"])
      now = System.os_time(:second)

      # The earlier of exp and iat + max_age_s, plus the skew.
      token = FakeIdP.id_token(idp, "u", %{"groups" => ["admins"], "iat" => now - 3_500})
      assert {:ok, _a, auth} = OIDC.verify(token)
      assert auth.expires_at == now + 100 + 60
      token = FakeIdP.id_token(idp, "u", %{"groups" => ["admins"], "exp" => now + 30})
      assert {:ok, a, auth} = OIDC.verify(token)
      assert auth.expires_at == now + 30 + 60

      assert %{} = a = Approvers.current(a.id, auth, auth.group_roles)
      assert Approvers.kill_switch?(a)

      # Once it has passed (or without one), the sign-in no longer counts.
      refute Approvers.current(a.id, %{auth | expires_at: now - 1}, auth.group_roles)
      refute Approvers.current(a.id, Map.delete(auth, :expires_at), auth.group_roles)
      refute Approvers.current(a.id, %{auth | expires_at: "never"}, auth.group_roles)
    end

    test "access tokens only when configured, with typ at+jwt and the audience" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u")
      at = &FakeIdP.id_token(idp, "u", &1, header: %{"typ" => "at+jwt"})
      assert {:error, :token_type} = OIDC.verify(at.(%{"aud" => "heals-api"}))

      configure(idp, token_types: [:access_token], audience: "heals-api")
      assert {:ok, _, _} = OIDC.verify(at.(%{"aud" => "heals-api"}))
      assert {:error, :wrong_audience} = OIDC.verify(at.(%{"aud" => idp.client_id}))
      # Not an ID token now.
      assert {:error, :token_type} = OIDC.verify(FakeIdP.id_token(idp, "u"))
    end

    test "nonce, for a client that sent one" do
      p = %{issuer: "https://i", client_id: "c", audience: "c"}
      now = System.os_time(:second)

      claims = %{
        "iss" => "https://i",
        "aud" => "c",
        "sub" => "s",
        "iat" => now,
        "exp" => now + 60
      }

      assert :ok = OIDC.validate(claims, p, :id_token, now)
      assert {:error, :wrong_nonce} = OIDC.validate(claims, p, :id_token, now, nonce: "n1")

      assert :ok = OIDC.validate(Map.put(claims, "nonce", "n1"), p, :id_token, now, nonce: "n1")

      assert {:error, :wrong_nonce} =
               OIDC.validate(Map.put(claims, "nonce", "n2"), p, :id_token, now, nonce: "n1")

      assert {:error, :wrong_nonce} =
               OIDC.validate(Map.put(claims, "nonce", "n12"), p, :id_token, now, nonce: "n1")
    end

    test "links: one identity per approver, checked" do
      idp = FakeIdP.start!()
      approver!("alice")
      approver!("bob")
      assert {:ok, cred} = Approvers.link_oidc("alice", by: "t", issuer: idp.issuer, subject: "u")

      assert {:ok, ^cred} =
               Approvers.link_oidc("alice", by: "t", issuer: idp.issuer, subject: "u")

      assert {:error, :subject_taken} =
               Approvers.link_oidc("bob", by: "t", issuer: idp.issuer, subject: "u")

      assert {:error, :invalid_issuer} =
               Approvers.link_oidc("bob", by: "t", issuer: "http://idp.example", subject: "u")

      assert {:error, :invalid_subject} =
               Approvers.link_oidc("bob", by: "t", issuer: idp.issuer, subject: "")

      assert {:error, :invalid_subject} =
               Approvers.link_oidc("bob", by: "t", issuer: idp.issuer, subject: "a\0b")

      assert {:error, :invalid_subject} =
               Approvers.link_oidc("bob", by: "t", issuer: nil, subject: "u")

      assert {:error, :too_long} =
               Approvers.link_oidc("bob",
                 by: "t",
                 issuer: idp.issuer,
                 subject: String.duplicate("u", 255)
               )

      assert {:error, :not_found} =
               Approvers.link_oidc("nobody", by: "t", issuer: idp.issuer, subject: "v")

      assert {:error, :invalid_by} = Approvers.link_oidc("bob", issuer: idp.issuer, subject: "v")

      assert {:error, :invalid_id} =
               Approvers.link_oidc("Bob!", by: "t", issuer: idp.issuer, subject: "v")

      assert :error = Approvers.oidc_approver(idp.issuer, nil)

      # A revoked link may go to someone else.
      :ok = Approvers.revoke("alice", by: "t")
      assert {:ok, ^cred} = Approvers.link_oidc("bob", by: "t", issuer: idp.issuer, subject: "u")
      assert {:ok, %{id: "bob"}, ^cred} = Approvers.oidc_approver(idp.issuer, "u")

      events =
        Repo.all(from e in IntentEntry, where: e.event == "approver_oidc_linked", select: e.data)

      assert length(events) == 2
    end

    test "mix healer.approvers oidc, and list" do
      approver!("alice")

      assert {:ok, "Linked: alice signs in as u-1 at https://idp.example." <> _} =
               CLI.run(~w(oidc alice --by root --issuer https://idp.example --subject u-1))

      assert {:error, "Not linked: invalid_issuer."} =
               CLI.run(~w(oidc alice --by root --issuer http://idp.example --subject u-1))

      {:ok, list} = CLI.run(["list"])
      assert list =~ "oidc: https://idp.example|u-1" and list =~ "active tokens: 0"

      assert {:ok,
              "Revoked every token and OIDC link of alice; no email sign-in or relays until add."} =
               CLI.run(~w(revoke alice --by root))

      {:ok, list} = CLI.run(["list"])
      refute list =~ "oidc:"
    end
  end

  describe "configuration" do
    test "a sound configuration passes; a bad one stops the healer" do
      idp = %{issuer: "https://idp.example", client_id: "heals"}
      configure(idp)
      assert :ok = OIDC.check()

      bad = [
        [issuer: "http://idp.example"],
        [issuer: "https://idp.example?x=1"],
        [issuer: 42],
        [client_id: ""],
        [audience: ""],
        [token_types: [:refresh_token]],
        [token_types: []],
        [algs: ["HS256"]],
        [algs: ["none"]],
        [map_by: [:name]],
        [map_by: [:email]],
        [ca_file: "/nonexistent/ca.pem"],
        [groups_claim: ""],
        [group_roles: [{"g", ["checkout=admin"]}]],
        [group_roles: [{"g", []}]],
        [group_roles: [:g]],
        [group_roles: :g]
      ]

      for opts <- bad do
        configure(idp, opts)
        assert {:error, "approvals OIDC: " <> _} = OIDC.check(), inspect(opts)
        # And a token from a misconfigured provider is refused.
        assert {:error, :bad_config} =
                 OIDC.verify(
                   FakeIdP.jws(%{"alg" => "RS256"}, %{"iss" => "https://idp.example"}, fn _ ->
                     "s"
                   end)
                 )
      end

      approvals = Application.get_env(:healer, :approvals)

      for providers <- [
            [[issuer: "https://a", client_id: "c"], [issuer: "https://a", client_id: "d"]],
            :x,
            [:x]
          ] do
        Application.put_env(
          :healer,
          :approvals,
          Keyword.put(approvals, :oidc, providers: providers)
        )

        assert {:error, _} = OIDC.check()
      end

      Application.put_env(:healer, :approvals, Keyword.delete(approvals, :oidc))
      assert :ok = OIDC.check()
    end

    test "http only to loopback" do
      assert {:ok, _} = HTTP.allowed("http://127.0.0.1:1/x")
      assert {:ok, _} = HTTP.allowed("http://localhost/x")
      assert {:ok, _} = HTTP.allowed("http://[::1]:8/x")
      assert {:error, :insecure_url} = HTTP.allowed("http://10.0.0.1/x")
      assert {:error, :insecure_url} = HTTP.allowed("ftp://x")
      assert {:error, :insecure_url} = HTTP.allowed("https://")
      assert {:error, :insecure_url} = HTTP.allowed(nil)
      assert {:error, _} = HTTP.get_json("http://127.0.0.1:1/", timeout_ms: 500)
    end

    test "fetch errors: not JSON, not an object, too large, slow, no jwks_uri" do
      {:ok, agent} = Agent.start_link(fn -> %{} end)

      pid =
        start_supervised!({Bandit, plug: {__MODULE__.Odd, agent}, ip: {127, 0, 0, 1}, port: 0})

      {:ok, {_, port}} = ThousandIsland.listener_info(pid)
      base = "http://127.0.0.1:#{port}"

      assert {:error, :not_json} = HTTP.get_json(base <> "/text", [])
      assert {:error, :not_an_object} = HTTP.get_json(base <> "/list", [])
      assert {:error, :too_large} = HTTP.get_json(base <> "/big", max_body: 1_000)
      assert {:error, _} = HTTP.get_json(base <> "/slow", timeout_ms: 200)
      assert {:error, {:status, 404}} = HTTP.get_json(base <> "/nope", [])

      for {doc, why} <- [
            {%{"issuer" => base}, :no_jwks_uri},
            {%{"issuer" => base, "jwks_uri" => "http://10.1.1.1/jwks"}, :insecure_jwks_uri},
            {%{"issuer" => base, "jwks_uri" => base <> "/no-keys"}, :no_keys}
          ] do
        Agent.update(agent, fn _ -> doc end)
        assert {:error, ^why} = Keys.fetch(%{issuer: base})
      end
    end
  end

  defmodule Odd do
    @moduledoc false
    import Plug.Conn

    def init(agent), do: agent

    def call(%{path_info: [".well-known", "openid-configuration"]} = conn, agent),
      do: send_resp(conn, 200, Jason.encode!(Agent.get(agent, & &1)))

    def call(%{path_info: ["no-keys"]} = conn, _), do: send_resp(conn, 200, ~s({"keys": 1}))
    def call(%{path_info: ["text"]} = conn, _), do: send_resp(conn, 200, "hello")
    def call(%{path_info: ["list"]} = conn, _), do: send_resp(conn, 200, "[]")

    def call(%{path_info: ["big"]} = conn, _),
      do: send_resp(conn, 200, Jason.encode!(%{x: String.duplicate("a", 5_000)}))

    def call(%{path_info: ["slow"]} = conn, _) do
      Process.sleep(1_000)
      send_resp(conn, 200, "{}")
    end

    def call(conn, _), do: send_resp(conn, 404, "")
  end

  describe "the approvals API" do
    setup do
      api = Application.get_env(:healer, :approvals_api)
      healing = Application.fetch_env!(:healer, :healing)

      on_exit(fn ->
        Application.put_env(:healer, :approvals_api, api)
        Application.put_env(:healer, :healing, healing)
      end)

      :ok
    end

    defp call(method, path, token, body \\ nil, remote_ip \\ {127, 0, 0, 1}) do
      conn =
        conn(method, path, body && Jason.encode!(body))
        |> Map.put(:remote_ip, remote_ip)
        |> put_req_header("content-type", "application/json")

      conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn
      Router.call(conn, Router.init([]))
    end

    test "an approval by OIDC email through the API is recorded as such, and counts", %{
      patient: p
    } do
      idp = FakeIdP.start!()
      configure(idp, map_by: [:email], email_domains: ["example.com"])
      approver!("alice@example.com")
      approver!("bob")
      degraded(p)
      {t, r} = waiting(p, TestRemedies.Purge)
      email = %{"email" => "alice@example.com", "email_verified" => true}

      assert %{status: 200, resp_body: body} =
               call(:post, "/v1/approvals/#{r.id}/approve", FakeIdP.id_token(idp, "u", email), %{
                 steps_hash: r.steps_hash
               })

      assert %{"remaining" => 1} = Jason.decode!(body)
      assert [%{credential: "email", channel: "api"}] = Healer.Approvals.decisions(r)
      assert :ok = Healer.Healing.approve(t.id, by: "bob")
    end

    test "device flow, then an OIDC token approves; the intent log names the issuer", %{
      patient: p
    } do
      idp = FakeIdP.start!(algs: ["ES256"])
      configure(idp)
      :ok = linked(idp, "alice", "u-alice")
      approver!("bob")
      {:ok, personal} = Approvers.issue_token("bob", by: "test")

      # What `heals login` does: device authorization, the person approves
      # in a browser, the client polls the token endpoint.
      http = [timeout_ms: 2_000]
      {:ok, disco} = HTTP.get_json(idp.issuer <> "/.well-known/openid-configuration", http)

      device =
        form(disco["device_authorization_endpoint"], client_id: idp.client_id, scope: "openid")

      assert %{"device_code" => code, "user_code" => user_code, "interval" => 1} = device

      poll = fn ->
        form(disco["token_endpoint"],
          grant_type: "urn:ietf:params:oauth:grant-type:device_code",
          device_code: code,
          client_id: idp.client_id
        )
      end

      assert %{"error" => "authorization_pending"} = poll.()
      FakeIdP.approve_device(idp, user_code, "u-alice")
      assert %{"id_token" => id_token, "refresh_token" => _} = poll.()

      assert %{status: 200} = conn = call(:get, "/v1/whoami", id_token)

      assert %{
               "id" => "alice",
               "auth" => %{"method" => "oidc", "issuer" => issuer, "subject" => "u-alice"}
             } =
               Jason.decode!(conn.resp_body)

      assert issuer == idp.issuer

      # Personal tokens keep working next to it.
      assert %{"auth" => %{"method" => "token"}} =
               call(:get, "/v1/whoami", personal).resp_body |> Jason.decode!()

      degraded(p)
      {_t, r} = waiting(p, TestRemedies.Purge)

      assert %{status: 200} =
               call(:post, "/v1/approvals/#{r.id}/approve", id_token, %{steps_hash: r.steps_hash})

      assert %{status: 200} =
               call(:post, "/v1/approvals/#{r.id}/approve", personal, %{steps_hash: r.steps_hash})

      entries =
        Repo.all(
          from e in IntentEntry,
            where: e.event == "approval",
            order_by: e.seq,
            select: e.data
        )

      assert [
               %{
                 "by" => "alice",
                 "auth" => %{"method" => "oidc", "issuer" => ^issuer, "subject" => "u-alice"}
               },
               %{"by" => "bob", "auth" => %{"method" => "token", "credential" => _}}
             ] = entries

      # Nothing in the log holds a token.
      refute Enum.any?(Repo.all(IntentEntry), &(inspect(&1.data) =~ id_token))
    end

    test "unauthenticated floods from an address don't lock OIDC approvers out" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u")

      Application.put_env(:healer, :approvals_api,
        rate_limit: [
          per_address_per_second: 0.001,
          per_address_burst: 2,
          per_token_per_second: 0.001,
          per_token_burst: 3
        ]
      )

      # Within the address's bucket: the issuer's keys are fetched.
      assert %{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u"))
      call(:get, "/nope", nil)
      assert %{status: 429} = call(:get, "/nope", nil)
      # A JWT claiming no approver is signed, so it spends its own identity's
      # bucket and is refused by the mapping; one from no configured issuer
      # proves nothing: 429.
      assert %{status: 401} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "stranger"))
      other = %{idp | issuer: "https://elsewhere.example"}
      assert %{status: 429} = call(:get, "/v1/whoami", FakeIdP.id_token(other, "u"))

      # Forged tokens naming alice prove nothing and spend nothing of hers.
      forged =
        FakeIdP.jws(
          %{"alg" => "RS256", "kid" => "k", "typ" => "JWT"},
          %{
            "iss" => idp.issuer,
            "sub" => "u",
            "aud" => idp.client_id,
            "iat" => System.os_time(:second),
            "exp" => System.os_time(:second) + 600
          },
          fn _ -> "sig" end
        )

      for _ <- 1..20, do: assert(%{status: 429} = call(:get, "/v1/whoami", forged))

      # Alice's own token still gets through, within her buckets (3 a
      # token, one spent above).
      for _ <- 1..2,
          do: assert(%{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u")))

      assert %{status: 429} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u"))
    end

    test "past the address's limit, failed signature checks are bounded; linked approvers keep theirs; valid tokens are still checked" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u")
      :ok = linked(idp, "bob", "b")

      Application.put_env(:healer, :approvals_api,
        rate_limit: [
          per_address_per_second: 0.001,
          per_address_burst: 2,
          failed_proofs_per_second: 0.001,
          failed_proofs_burst: 3
        ]
      )

      # Alice signs in within the address's bucket; then it is drained.
      assert %{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u"))
      assert %{status: 404} = call(:get, "/nope", nil)

      forged = fn sub ->
        FakeIdP.jws(
          %{"alg" => "RS256", "kid" => "k1", "typ" => "JWT"},
          %{
            "iss" => idp.issuer,
            "sub" => sub,
            "aud" => idp.client_id,
            "iat" => System.os_time(:second),
            "exp" => System.os_time(:second) + 600
          },
          fn _ -> String.duplicate("s", 256) end
        )
      end

      # Forged tokens naming nobody linked: their failed checks use up the
      # address's room for checks...
      for _ <- 1..20, do: assert(%{status: 429} = call(:get, "/v1/whoami", forged.("x")))

      # ...so, while checks past the buckets are all held (as checks that
      # take long would), a valid token of someone unlinked waits at most
      # 50 ms for one and is refused without being checked...
      Application.put_env(:healer, :approvals_api,
        rate_limit: [
          per_address_per_second: 0.001,
          per_address_burst: 2,
          failed_proofs_per_second: 0.001,
          failed_proofs_burst: 3,
          unproven_checks_at_once: 1,
          unproven_checks_wait_ms: 50
        ]
      )

      test_pid = self()

      early =
        spawn(fn ->
          Throttle.slot(:approvals_unproven_checks, 1, 0, fn ->
            send(test_pid, :held)
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive :held
      :ok = linked(idp, "carol", "c")
      :ok = Approvers.disable("carol", by: "test")
      assert %{status: 429} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "c"))

      # ...but bob, linked and never signed in since the start, has a bucket
      # of his own, and is checked outright.
      assert %{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "b"))

      # Once a check is free, carol's valid token is checked too (and her
      # disabled approver refused), not refused for the drained buckets.
      Process.exit(early, :kill)
      assert %{status: 401} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "c"))

      Application.put_env(:healer, :approvals_api,
        rate_limit: [
          per_address_per_second: 0.001,
          per_address_burst: 2,
          failed_proofs_per_second: 0.001,
          failed_proofs_burst: 3
        ]
      )

      # Bob, from his own bucket, gets through again.
      assert %{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "b"))

      # So do alice's token and a fresh one of hers.
      assert %{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u"))

      assert %{status: 200} =
               call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u", %{"nonce" => "fresh"}))

      # Past the buckets, checks run only a few at a time: hold them all
      # (as checks that take long would), and wait at most 50 ms for one.
      Application.put_env(:healer, :approvals_api,
        rate_limit: [
          per_address_per_second: 0.001,
          per_address_burst: 2,
          failed_proofs_per_second: 0.001,
          failed_proofs_burst: 3,
          unproven_checks_at_once: 1,
          unproven_checks_wait_ms: 50
        ]
      )

      test_pid = self()

      holder =
        spawn(fn ->
          Throttle.slot(:approvals_unproven_checks, 1, 0, fn ->
            send(test_pid, :held)
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive :held

      # Forged tokens naming her from another address drain her bucket
      # there, not here: a fresh token of hers is checked outright.
      for _ <- 1..10, do: call(:get, "/v1/whoami", forged.("u"), nil, {10, 0, 0, 9})
      assert %{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u", %{"n" => 2}))

      # From this address they drain it here: her next fresh token waits
      # for a check and, past the wait, is refused without being checked.
      for _ <- 1..5, do: assert(%{status: 429} = call(:get, "/v1/whoami", forged.("u")))
      assert %{status: 429} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u", %{"n" => 3}))

      # A holder that dies gives its slot back, and the token gets through.
      Process.exit(holder, :kill)
      assert %{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u", %{"n" => 4}))
    end

    test "past the address's limit, only keys already held prove a token" do
      idp = FakeIdP.start!()
      configure(idp, [], jwks_min_refresh_ms: 60_000)
      :ok = linked(idp, "alice", "u")

      Application.put_env(:healer, :approvals_api,
        rate_limit: [per_address_per_second: 0.001, per_address_burst: 1]
      )

      call(:get, "/nope", nil)
      # No key held yet: it is refused without waiting for a fetch, and the
      # issuer's keys are read in the background...
      assert %{status: 429} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u"))
      eventually(fn -> FakeIdP.get(idp, :jwks_fetches) == 1 end)
      eventually(fn -> match?({:ok, _}, OIDC.proven_subject(FakeIdP.id_token(idp, "u"))) end)

      # ...so the next one proves itself, and more misses fetch no more.
      assert %{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u"))

      for _ <- 1..5,
          do:
            OIDC.proven_subject(FakeIdP.id_token(idp, "u", %{}, header: %{"kid" => "other-kid"}))

      Process.sleep(100)
      assert FakeIdP.get(idp, :jwks_fetches) == 1
    end

    test "the issuers' keys are read at start" do
      idp = FakeIdP.start!()
      configure(idp)
      assert :ok = OIDC.warm_keys()
      eventually(fn -> FakeIdP.get(idp, :jwks_fetches) == 1 end)
    end

    test "a subject with a NUL or a control character is refused, never looked up" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u")

      Application.put_env(:healer, :approvals_api,
        rate_limit: [per_address_per_second: 0.001, per_address_burst: 1]
      )

      assert {:ok, _, _} = OIDC.verify(FakeIdP.id_token(idp, "u"))

      for sub <- ["u\0", "a\nb", String.duplicate("x", 256)] do
        assert {:error, :bad_subject} = OIDC.verify(FakeIdP.id_token(idp, sub)), inspect(sub)
        assert :error = OIDC.proven_subject(FakeIdP.id_token(idp, sub))
        assert :error = Approvers.oidc_approver(idp.issuer, sub)
      end

      call(:get, "/nope", nil)

      unsigned =
        FakeIdP.jws(
          %{"alg" => "RS256", "kid" => "k", "typ" => "JWT"},
          %{"iss" => idp.issuer, "sub" => "u\0", "aud" => idp.client_id},
          fn _ -> "sig" end
        )

      assert %{status: 429} = call(:get, "/v1/whoami", unsigned)
      assert %{status: 429} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u\0"))
    end

    test "a refused OIDC token counts as a failed attempt; rate limits per identity" do
      idp = FakeIdP.start!()
      configure(idp)
      :ok = linked(idp, "alice", "u")
      wrong = FakeIdP.id_token(idp, "u", %{"aud" => "x"})
      assert %{status: 401} = call(:get, "/v1/whoami", wrong)
      for _ <- 1..9, do: call(:get, "/v1/whoami", wrong)
      assert %{status: 429} = call(:get, "/v1/whoami", wrong)

      Throttle.reset()

      Application.put_env(:healer, :approvals_api,
        rate_limit: [
          per_address_per_second: 100,
          per_address_burst: 100,
          per_token_per_second: 1,
          per_token_burst: 2
        ]
      )

      t = FakeIdP.id_token(idp, "u")
      assert %{status: 200} = call(:get, "/v1/whoami", t)
      assert %{status: 200} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u"))
      # A fresh token for the same identity shares its bucket.
      assert %{status: 429} = call(:get, "/v1/whoami", FakeIdP.id_token(idp, "u"))
    end
  end

  defp form(url, fields) do
    %URI{host: host, port: port, path: path} = URI.parse(url)
    {:ok, conn} = Mint.HTTP.connect(:http, host, port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        path,
        [{"content-type", "application/x-www-form-urlencoded"}],
        URI.encode_query(fields)
      )

    body = recv(conn, ref, [])
    Mint.HTTP.close(conn)
    Jason.decode!(body)
  end

  defp recv(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 2_000)
    acc = acc ++ for({:data, ^ref, d} <- responses, do: d)

    if Enum.any?(responses, &match?({:done, ^ref}, &1)),
      do: IO.iodata_to_binary(acc),
      else: recv(conn, ref, acc)
  end
end
