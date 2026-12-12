defmodule Healer.Approvals.OIDC do
  @moduledoc """
  Identity method: an approver signed in with an OpenID Connect provider
  (`Healer.Approvals.Approvers`, `identities:`). The bearer token is an ID
  token (or, if configured, a JWT access token, RFC 9068) from a configured
  issuer; it counts only if all of this holds:

    * it is a compact JWS (`Healer.Approvals.OIDC.JWT`) with an `alg` the
      provider allows (default: every asymmetric one the healer verifies;
      never `none` or `HS*`), and its signature holds under the issuer's key
      for its `kid` (`Healer.Approvals.OIDC.Keys`: discovery and JWKS over
      TLS, cached, bounded, refreshed when the issuer rotates keys);
    * `iss` is the configured issuer exactly;
    * ID token: header `typ` absent or `JWT`, `aud` holds the `client_id`,
      and `azp`, when present, is the `client_id`. Access token (only with
      `token_types: [:access_token]`): `typ` `at+jwt`, `aud` holds the
      configured `audience`;
    * `exp` is in the future, `nbf` (if any) and `iat` not in the future,
      each within `skew_s` (60 s); `iat` at most `max_age_s` (1 hour) ago;
    * `sub` is UTF-8 text of 1 to 255 bytes with no control character
      (no NUL, newline or DEL);
    * the identity maps to an approver who exists and is enabled, and
      `iat` is later than the last revocation of the approver and of its
      link (`Healer.Approvals.Approvers`, `not_before`) by more than
      `skew_s`, so a token from
      before `revoke` doesn't work again once the approver is restored.

  ## Mapping to approvers

  Never by creating approvers: an identity that maps to no approver is
  refused. By `map_by` (default `[:subject]`), in order:

    * `:subject`: an explicit link from the issuer and subject to an approver
      (`mix healer.approvers oidc <id> --issuer <url> --subject <sub>`);
    * `:email`: the approver whose id is the token's `email`, with only
      ASCII letters lowercased; an address with any other character is
      refused as sent, never normalised or folded to ASCII (U+212A KELVIN
      SIGN is not `k`), only when `email_verified` is `true` and the domain is one of the
      provider's `email_domains` (which `:email` requires), and the
      approver is not revoked (`Healer.Approvals.Approvers.revoke/2`: there
      is no link to revoke, so the approver itself is marked).

  ## Roles from groups

  Off by default. With `group_roles: [{"<group>", ["<glob>=<role>", ...]}]`,
  an approver signed in with a token whose `groups_claim` (default
  `"groups"`) lists the group also holds those roles, for that request
  only. They are added to the approver's own roles; a group never makes
  anyone an approver.

  ## Configuration

      config :healer, :approvals,
        identities: [Healer.Approvals.Approvers.Token, Healer.Approvals.OIDC],
        oidc: [
          providers: [
            [issuer: "https://idp.example.com/realms/ops", client_id: "heals",
             ca_file: "/etc/heals/idp-ca.pem",        # optional: pin the IdP's CA
             map_by: [:subject],                      # or [:subject, :email]
             email_domains: ["example.com"],
             group_roles: [{"oncall-checkout", ["checkout/*=approve"]}]]
          ],
          skew_s: 60, max_age_s: 3_600
        ]

  `HEALS_OIDC_ISSUER`, `HEALS_OIDC_CLIENT_ID` (and optionally
  `HEALS_OIDC_AUDIENCE`, `HEALS_OIDC_CA`, `HEALS_OIDC_MAP_BY`,
  `HEALS_OIDC_EMAIL_DOMAINS`, `HEALS_OIDC_TOKEN_TYPES`) configure one
  provider and turn the method on. A bad configuration stops the healer
  from starting (`check/0`).
  """

  require Logger

  alias Healer.Approvals.{Approver, Approvers}
  alias Healer.Approvals.OIDC.{HTTP, JWT, Keys}

  @defaults [skew_s: 60, max_age_s: 3_600]
  @max_groups 256
  @email_re ~r/\A[a-z0-9._%+-]{1,64}@([a-z0-9.-]{1,253})\z/

  @typedoc "A provider, checked (`providers/0`)."
  @type provider :: %{
          issuer: String.t(),
          client_id: String.t(),
          audience: String.t(),
          token_types: [:id_token | :access_token],
          algs: [String.t()],
          map_by: [:subject | :email],
          email_domains: [String.t()],
          ca_file: String.t() | nil,
          groups_claim: String.t(),
          group_roles: [{String.t(), [map()]}]
        }

  @doc """
  The approver behind an OIDC token: `{:ok, approver, auth}` or `:error`.
  `auth` names the credential (for rate limits), the method, the issuer and
  the subject (for the intent log), and when the token stops counting
  (`expires_at`, unix seconds).
  """
  @spec authenticate(String.t()) :: {:ok, Approver.t(), map()} | :error
  def authenticate(bearer) do
    case verify(bearer) do
      {:ok, a, auth} ->
        {:ok, a, auth}

      {:error, :not_a_jwt} ->
        :error

      {:error, why} ->
        Logger.info("approvals: OIDC token refused: #{inspect(why)}")
        :error
    end
  end

  @doc "Like `authenticate/1`, with the reason a token is refused."
  @spec verify(String.t()) :: {:ok, Approver.t(), map()} | {:error, term()}
  def verify(bearer) do
    with {:ok, d} <- decode(bearer),
         {:ok, p} <- provider(d.claims["iss"]),
         {:ok, kind} <- kind(d.header, p),
         :ok <- alg_allowed(d.header["alg"], p),
         {:ok, jwk} <- Keys.key(p, d.header["kid"], d.header["alg"]),
         :ok <- if(JWT.verify(d, jwk), do: :ok, else: {:error, :bad_signature}),
         :ok <- validate(d.claims, p, kind, System.os_time(:second)),
         {:ok, a, cred, via} <- map(d.claims, p) do
      extra = group_roles(d.claims, p)

      {:ok, %{a | roles: Enum.uniq(a.roles ++ extra)},
       %{
         credential: cred,
         method: "oidc",
         issuer: p.issuer,
         subject: d.claims["sub"],
         via: via,
         group_roles: extra,
         issued_at: iat(d.claims),
         expires_at: expires_at(d.claims)
       }}
    end
  end

  # When the token stops counting (unix seconds): its exp or iat + max_age_s,
  # whichever is first, plus the skew `validate/5` allows. Its group roles
  # and the sign-in itself end there, also for a request whose body arrives
  # later (`Approvers.current/3`).
  defp expires_at(claims) do
    {:ok, exp} = time(claims, "exp", :required)
    {:ok, iat} = time(claims, "iat", :required)
    min(exp, iat + cfg(:max_age_s)) + cfg(:skew_s)
  end

  @doc """
  The identity a JWT bearer proves without fetching anything or reading the
  database: `{:ok, key}` (`"<issuer>|<sub>"`) when OIDC is on, the token
  names a configured issuer, its signature holds under a key already held
  for that issuer (`Healer.Approvals.OIDC.Keys.cached_key/3`), and its
  claims hold (`validate/5`: issuer, audience, times, subject); else
  `:error`, also when no key is held yet. Only for rate limits: past its
  address's limit, the approvals API lets such a request spend a bucket of
  its own identity's, which a forged token can't (`verify/1` then decides
  whom it maps to).
  """
  #
  # `signed: true`: the caller already proved this very token's signature
  # (the approvals API keeps the hashes of tokens it proved): only its
  # claims are checked again, so it can't outlive its times.
  @spec proven_subject(term(), keyword()) :: {:ok, String.t()} | :error
  def proven_subject(bearer, opts \\ [])

  def proven_subject(bearer, opts) when is_binary(bearer) do
    with true <- __MODULE__ in identities(),
         {:ok, d} <- decode(bearer),
         {:ok, p} <- provider(d.claims["iss"]),
         {:ok, kind} <- kind(d.header, p),
         :ok <- alg_allowed(d.header["alg"], p),
         true <- opts[:signed] == true or signed?(d, p),
         :ok <- validate(d.claims, p, kind, System.os_time(:second)) do
      {:ok, p.issuer <> "|" <> d.claims["sub"]}
    else
      _ -> :error
    end
  end

  def proven_subject(_bearer, _opts), do: :error

  defp signed?(d, p) do
    case cached_key(p, d.header["kid"], d.header["alg"]) do
      {:ok, jwk} -> JWT.verify(d, jwk)
      :error -> false
    end
  end

  @doc """
  The identity a JWT bearer claims (`"<issuer>|<sub>"`, as
  `proven_subject/2` would prove it), read without checking anything but
  its form and its issuer: `{:ok, key}` or `:error`. Only to pick the
  bucket an unproven token's signature check is charged to.
  """
  @spec claimed_subject(term()) :: {:ok, String.t()} | :error
  def claimed_subject(bearer) when is_binary(bearer) do
    with true <- __MODULE__ in identities(),
         {:ok, d} <- decode(bearer),
         {:ok, p} <- provider(d.claims["iss"]),
         sub when is_binary(sub) <- d.claims["sub"],
         true <- subject?(sub) do
      {:ok, p.issuer <> "|" <> sub}
    else
      _ -> :error
    end
  end

  def claimed_subject(_bearer), do: :error

  # A key already held; when there is none, the issuer's keys are read in
  # the background (`Keys.warm/1`, at most once per jwks_min_refresh_ms).
  defp cached_key(p, kid, alg) do
    with :error <- Keys.cached_key(p, kid, alg) do
      Keys.warm(p)
      :error
    end
  end

  @doc """
  Reads every configured issuer's keys in the background, when OIDC is on
  (at start, so approvers past their address's limit can be proven).
  """
  @spec warm_keys() :: :ok
  def warm_keys do
    with true <- __MODULE__ in identities(),
         {:ok, list} <- providers() do
      Enum.each(list, &Keys.warm/1)
    end

    :ok
  end

  defp identities, do: Application.get_env(:healer, :approvals, [])[:identities] || []

  # Personal tokens and other bearers are not JWTs: refused quietly.
  defp decode(bearer) do
    case JWT.decode(bearer) do
      {:ok, d} -> {:ok, d}
      {:error, :malformed} -> {:error, :not_a_jwt}
      {:error, why} -> {:error, why}
    end
  end

  defp provider(iss) when is_binary(iss) do
    case providers() do
      {:ok, list} ->
        case Enum.find(list, &(&1.issuer == iss)) do
          nil -> {:error, :unknown_issuer}
          p -> {:ok, p}
        end

      {:error, _} ->
        {:error, :bad_config}
    end
  end

  defp provider(_iss), do: {:error, :no_issuer}

  # An ID token unless it says it is a JWT access token (RFC 9068), and only
  # the kinds the provider accepts.
  defp kind(header, p) do
    kind =
      case header["typ"] do
        t when t in [nil, "JWT"] -> :id_token
        t when t in ["at+jwt", "application/at+jwt"] -> :access_token
        _ -> nil
      end

    if kind in p.token_types, do: {:ok, kind}, else: {:error, :token_type}
  end

  defp alg_allowed(alg, p), do: if(alg in p.algs, do: :ok, else: {:error, :alg_not_allowed})

  @doc """
  Checks a token's claims for `provider` and `kind` at unix time `now`:
  `:ok` or `{:error, why}`. `opts`: `nonce:`, the nonce a client sent (the
  authorization code flow), which the token must carry.
  """
  @spec validate(map(), provider(), :id_token | :access_token, integer(), keyword()) ::
          :ok | {:error, atom()}
  def validate(claims, p, kind, now, opts \\ []) do
    skew = cfg(:skew_s)

    with :ok <- rule(claims["iss"] == p.issuer, :wrong_issuer),
         :ok <- audience(claims, p, kind),
         {:ok, exp} <- time(claims, "exp", :required),
         :ok <- rule(now < exp + skew, :expired),
         {:ok, nbf} <- time(claims, "nbf", :optional),
         :ok <- rule(nbf == nil or nbf <= now + skew, :not_yet_valid),
         {:ok, iat} <- time(claims, "iat", :required),
         :ok <- rule(iat <= now + skew, :issued_in_the_future),
         :ok <- rule(now - iat <= cfg(:max_age_s) + skew, :too_old),
         :ok <- rule(subject?(claims["sub"]), :bad_subject) do
      nonce(claims["nonce"], opts[:nonce])
    end
  end

  defp rule(true, _why), do: :ok
  defp rule(_false, why), do: {:error, why}

  # An ID token for this client (OpenID Connect Core 3.1.3.7): its `aud`
  # holds `client_id`; other audiences are trusted only with `azp` naming
  # this client, and without `azp` the client must be its only audience. A
  # token carrying an access token's claims (`scp`, `appid`, `cid`, as
  # Microsoft Entra and Okta write them) is not taken as an ID token.
  defp audience(claims, p, :id_token) do
    only? = claims["aud"] in [p.client_id, [p.client_id]]

    with :ok <- rule(p.client_id in auds(claims["aud"]), :wrong_audience),
         :ok <- rule(claims["azp"] in [nil, p.client_id], :wrong_azp),
         :ok <- rule(claims["azp"] != nil or only?, :untrusted_audience) do
      rule(not Enum.any?(~w(scp appid cid), &Map.has_key?(claims, &1)), :access_token_claims)
    end
  end

  defp audience(claims, p, :access_token),
    do: rule(p.audience in auds(claims["aud"]), :wrong_audience)

  defp auds(aud) when is_binary(aud), do: [aud]
  defp auds(aud) when is_list(aud), do: Enum.filter(aud, &is_binary/1)
  defp auds(_aud), do: []

  defp time(claims, key, need) do
    case claims[key] do
      t when is_integer(t) -> {:ok, t}
      t when is_float(t) -> {:ok, trunc(t)}
      nil when need == :optional -> {:ok, nil}
      _ -> {:error, Map.fetch!(%{"exp" => :bad_exp, "nbf" => :bad_nbf, "iat" => :bad_iat}, key)}
    end
  end

  # As `Approvers.link_oidc/2` takes one (no NUL or other control, 1 to
  # 255 bytes). Anything else is never looked up.
  defp subject?(sub), do: Approvers.subject_text?(sub)

  defp nonce(_claim, nil), do: :ok

  defp nonce(claim, nonce) when is_binary(claim) and is_binary(nonce) do
    if byte_size(claim) == byte_size(nonce) and Plug.Crypto.secure_compare(claim, nonce),
      do: :ok,
      else: {:error, :wrong_nonce}
  end

  defp nonce(_claim, _nonce), do: {:error, :wrong_nonce}

  # --- Mapping --------------------------------------------------------------

  defp map(claims, p) do
    Enum.find_value(p.map_by, {:error, :unknown_subject}, fn
      :subject ->
        case Approvers.oidc_approver(p.issuer, claims["sub"], iat(claims)) do
          {:ok, a, cred} -> {:ok, a, cred, "subject"}
          :error -> nil
        end

      :email ->
        with {:ok, email} <- verified_email(claims, p),
             %Approver{} = a <- Approvers.unrevoked(email),
             true <- Approvers.issued_after?(a.not_before, iat(claims)) do
          {:ok, a, "email:" <> email, "email"}
        else
          _ -> nil
        end
    end)
  end

  defp iat(claims) do
    case time(claims, "iat", :required) do
      {:ok, iat} -> iat
      _ -> nil
    end
  end

  # Only an address the IdP says it verified (`email_verified` exactly
  # true), in one of the provider's domains.
  defp verified_email(%{"email" => email, "email_verified" => true}, p) when is_binary(email) do
    # Exact but for ASCII case, and ASCII only as the IdP sent it: Unicode
    # case folding, and NFC too, map some characters to ASCII letters
    # (U+212A KELVIN SIGN to "k"), which would map another verified address
    # to this approver. So an address with any other character is refused
    # before anything is folded.
    email = if ascii?(email), do: String.downcase(email, :ascii), else: ""

    case Regex.run(@email_re, email) do
      [_, domain] -> if domain in p.email_domains, do: {:ok, email}, else: :error
      _ -> :error
    end
  end

  defp verified_email(_claims, _p), do: :error

  defp ascii?(text), do: for(<<c <- text>>, reduce: true, do: (ok -> ok and c < 128))

  # The roles the token's groups add, for this request only (`auth`'s
  # `group_roles:`, so a later re-check keeps them).
  defp group_roles(_claims, %{group_roles: []}), do: []

  defp group_roles(claims, p) do
    groups =
      case claims[p.groups_claim] do
        list when is_list(list) and length(list) <= @max_groups -> Enum.filter(list, &is_binary/1)
        _ -> []
      end

    for({group, roles} <- p.group_roles, group in groups, role <- roles, do: role) |> Enum.uniq()
  end

  # --- Configuration --------------------------------------------------------

  @doc """
  Whether the OIDC configuration is sound: `:ok` or `{:error, text}`. The
  healer checks it at start.
  """
  @spec check() :: :ok | {:error, String.t()}
  def check do
    case providers() do
      {:ok, _} -> :ok
      {:error, text} -> {:error, "approvals OIDC: " <> text}
    end
  end

  @doc "The configured providers, checked: `{:ok, list}` or `{:error, text}`."
  @spec providers() :: {:ok, [provider()]} | {:error, String.t()}
  def providers do
    raw = (Application.get_env(:healer, :approvals, [])[:oidc] || [])[:providers] || []

    with {:ok, list} <- each(raw) do
      issuers = Enum.map(list, & &1.issuer)

      if length(Enum.uniq(issuers)) == length(issuers),
        do: {:ok, list},
        else: {:error, "an issuer is configured twice"}
    end
  end

  defp each(raw) when is_list(raw) do
    Enum.reduce_while(raw, {:ok, []}, fn p, {:ok, acc} ->
      case provider_config(p) do
        {:ok, p} -> {:cont, {:ok, acc ++ [p]}}
        {:error, text} -> {:halt, {:error, text}}
      end
    end)
  end

  defp each(_raw), do: {:error, "providers must be a list"}

  defp provider_config(p) when is_list(p), do: provider_config(Map.new(p))

  defp provider_config(%{} = p) do
    with {:ok, issuer} <- issuer(p[:issuer]),
         {:ok, tokens} <- tokens(p),
         {:ok, mapping} <- mapping(p),
         :ok <- need(is_nil(p[:ca_file]) or File.regular?(p[:ca_file]), "ca_file") do
      {:ok, Map.merge(%{issuer: issuer, ca_file: p[:ca_file]}, Map.merge(tokens, mapping))}
    end
  end

  defp provider_config(_p), do: {:error, "a provider must be a keyword list"}

  defp issuer(issuer) do
    with :ok <- need(is_binary(issuer) and byte_size(issuer) <= 255, "issuer"),
         {:ok, uri} <- issuer_uri(issuer),
         :ok <- need(is_nil(uri.query) and is_nil(uri.fragment), "issuer (no query)") do
      {:ok, issuer}
    end
  end

  # Which tokens: client id, audience, kinds, algorithms.
  defp tokens(p) do
    audience = p[:audience] || p[:client_id]
    token_types = p[:token_types] || [:id_token]
    algs = p[:algs] || JWT.algorithms()

    with :ok <- need(text?(p[:client_id]), "client_id"),
         :ok <- need(text?(audience), "audience"),
         :ok <- need(subset?(token_types, [:id_token, :access_token]), "token_types"),
         :ok <- need(subset?(algs, JWT.algorithms()), "algs") do
      {:ok, %{client_id: p[:client_id], audience: audience, token_types: token_types, algs: algs}}
    end
  end

  # Who it is: subject or email, and roles from groups.
  defp mapping(p) do
    map_by = p[:map_by] || [:subject]
    domains = Enum.map(p[:email_domains] || [], &String.downcase(&1, :ascii))
    groups_claim = p[:groups_claim] || "groups"

    with :ok <- need(subset?(map_by, [:subject, :email]), "map_by"),
         :ok <- need(:email not in map_by or domains != [], "email_domains (for map_by :email)"),
         :ok <- need(text?(groups_claim), "groups_claim"),
         {:ok, group_roles} <- group_roles(p[:group_roles] || []) do
      {:ok,
       %{
         map_by: map_by,
         email_domains: domains,
         groups_claim: groups_claim,
         group_roles: group_roles
       }}
    end
  end

  defp issuer_uri(issuer) do
    case HTTP.allowed(issuer) do
      {:ok, uri} -> {:ok, uri}
      _ -> {:error, "issuer must be https (or http to loopback): #{inspect(issuer)}"}
    end
  end

  defp need(true, _what), do: :ok
  defp need(_false, what), do: {:error, "bad #{what}"}

  defp text?(s), do: is_binary(s) and s != "" and byte_size(s) <= 255

  defp subset?(list, allowed),
    do: is_list(list) and list != [] and Enum.all?(list, &(&1 in allowed))

  defp group_roles(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      {group, roles}, {:ok, acc} when is_binary(group) and group != "" ->
        case Approvers.parse_roles(roles) do
          {:ok, parsed} when parsed != [] -> {:cont, {:ok, acc ++ [{group, parsed}]}}
          _ -> {:halt, {:error, "bad group_roles for #{inspect(group)}"}}
        end

      _other, _acc ->
        {:halt, {:error, "bad group_roles"}}
    end)
  end

  defp group_roles(_list), do: {:error, "bad group_roles"}

  @doc false
  def cfg(key) do
    oidc = Application.get_env(:healer, :approvals, [])[:oidc] || []
    Keyword.get(oidc, key, @defaults[key])
  end
end
