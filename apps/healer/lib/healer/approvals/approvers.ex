defmodule Healer.Approvals.Approvers do
  @moduledoc """
  Approvers, their roles and their personal tokens.

  ## Roles

  An approver's roles are `{scope, role}` pairs. The scope is a patient glob:
  `*` matches any run of characters, and `name/*` also matches `name` itself,
  so `checkout/*` covers `checkout` and `checkout/production`. Roles add up:

    * `approve`: may see, approve and deny the patient's requests;
    * `deny`: may see and deny them (an on-call engineer who can stop a
      treatment but not start one);
    * `lift_freeze`: may see the patient's security freeze and lift it
      (`Healer.Healing.Security.lift/2`), so its treatments may run without
      people again. Apart from `approve`: who answers one request needn't
      be who ends the freeze;
    * `kill_switch`: may turn the healer's kill switch on or off (scope `*`);
    * `policy_reload`: may have the healer read its signed policy file
      again (`Healer.Healing.PolicyFile.reload/1`, scope `*`). It can't
      change the policy: only the policy key's signature can.

  ## Tokens

  A personal token is `heals_<credential id>_<secret>`: a 24-hex-character
  id to find the credential, and 32 random bytes. Only a PBKDF2-HMAC-SHA-384
  hash of the secret is stored (16-byte salt, `token_iterations`, default
  #{210_000}), and the derived hashes are compared in constant time. The
  credential id is looked up first and is not secret: a token naming no
  active credential is refused without deriving anything. A token
  is printed once, when it is made (`issue_token/2`); issuing a new one
  revokes the approver's old tokens (not its OIDC links; `revoke/2` revokes
  both). The healer reads the credential on
  every request, so a revoked token stops working at once.

  `revoke/2` also marks the approver revoked: sign-in that rests on no
  credential row of its own (an OIDC token mapped by its verified email, a
  webhook relaying the approver's answer) is refused until the approver is
  saved again (`save/2`). A token issued or an OIDC subject linked after
  `revoke/2` is a new credential and works.

  The time of the last `revoke/2` (or `disable/2`) is kept for good
  (`not_before`, on the approver and on each credential it revoked):
  `save/2` and `link_oidc/2` don't clear it. An OIDC token issued (`iat`) at
  or before it, or within the OIDC clock skew (`skew_s`) after it, is
  refused, at sign-in and when an answer is checked (`current/3`), so a
  stolen token doesn't work again once the approver is restored (a token
  the provider issues within `skew_s` of a revocation never works; sign
  in again after that); and an approval given at or before it, or with a credential
  revoked since (a personal token replaced by `issue_token/2`), no longer
  counts (`approval_holds?/4`).

  ## Identity methods

  `authenticate/1` tries each configured method (`:approvals`, `identities:`,
  default `[#{inspect(__MODULE__)}.Token]`), each a module with
  `authenticate(bearer) :: {:ok, Approver.t(), auth} | :error`, where `auth`
  is a map with at least `credential:` (the rate limit key) and `method:`
  (what the intent log records). `Healer.Approvals.OIDC` maps a verified
  OIDC token's issuer and subject to an approver through a credential with
  `method: "oidc"` and `subject: "<issuer>|<sub>"` (`link_oidc/2`).

  Every change is written to the intent log first.
  """

  import Ecto.Query

  alias Healer.Approvals.{ActiveTokens, Approver, Credential, OIDC, Webhook}
  alias Healer.Approvals.OIDC.HTTP
  alias Healer.Healing.IntentLog
  alias Healer.LogText
  alias Healer.Repo

  @roles ~w(approve deny lift_freeze kill_switch policy_reload)
  @max_approvers 1_000
  @max_roles 32
  @max_relays 16
  @name_bytes 128
  @iterations 210_000
  @id_re ~r/\A[a-z0-9][a-z0-9._@-]{0,63}\z/
  @scope_re ~r/\A[A-Za-z0-9._:\/@*-]{1,128}\z/
  @token_re ~r/\Aheals_([0-9a-f]{24})_([A-Za-z0-9_-]{43})\z/

  @doc "The roles there are."
  @spec roles() :: [String.t()]
  def roles, do: @roles

  @doc "An enabled approver by id, or nil."
  @spec get(String.t()) :: Approver.t() | nil
  def get(id) when is_binary(id) do
    if valid_id?(id) do
      Repo.one(from a in Approver, where: a.id == ^id and is_nil(a.disabled_at))
    end
  end

  def get(_id), do: nil

  @doc """
  An enabled approver that `revoke/2` has not revoked, or nil: for sign-in
  without a credential row of its own (OIDC by email, webhook relays).
  """
  @spec unrevoked(String.t()) :: Approver.t() | nil
  def unrevoked(id) do
    case get(id) do
      %Approver{revoked_at: nil} = a -> a
      _ -> nil
    end
  end

  @doc """
  The approver as it stands now, for an answer or a change that was
  authenticated earlier (the request body may have arrived much later):
  nil once the approver is disabled, once the credential the request signed
  in with (`auth`'s `credential:`, for a personal token or a linked OIDC
  subject) is revoked, or, for sign-in with no credential row of its own
  (OIDC by email, a webhook relay), once the approver is revoked, and for
  OIDC once the token has expired (`auth`'s `expires_at`). Its roles
  are read again; `extra_roles` (an OIDC token's group roles, which hold for
  that request only) are added to them.
  """
  @spec current(String.t(), map() | nil, [map()]) :: Approver.t() | nil
  def current(id, auth, extra_roles \\ [])

  def current(id, %{method: "shell"}, extra), do: id |> get() |> with_roles(extra)

  # An OIDC sign-in ends with its token (`expires_at`), however long the
  # body took: its group roles rest on the provider's word, which holds
  # only that long.
  def current(id, %{method: "oidc"} = auth, extra) do
    at = auth[:expires_at]

    if is_integer(at) and System.os_time(:second) < at,
      do: current_with_credential(id, auth, extra)
  end

  def current(id, %{method: "token"} = auth, extra), do: current_with_credential(id, auth, extra)

  # A webhook relay: also signed after the approver's last revocation.
  def current(id, %{method: "webhook_signature"} = auth, extra) do
    case unrevoked(id) do
      %Approver{not_before: nb} = a ->
        if relayed_after?(nb, auth[:issued_at]), do: with_roles(a, extra)

      nil ->
        nil
    end
  end

  def current(id, _auth, extra), do: id |> unrevoked() |> with_roles(extra)

  defp current_with_credential(id, %{method: method, credential: cred} = auth, extra)
       when is_binary(cred) do
    a =
      if method == "oidc" and auth[:via] == "email",
        do: id |> unrevoked() |> issued_after(auth[:issued_at]),
        else: with_credential(id, cred, method, auth[:issued_at])

    with_roles(a, extra)
  end

  defp current_with_credential(_id, _auth, _extra), do: nil

  # An OIDC token also must be issued after the last revocation of its
  # credential and of its approver.
  defp with_credential(id, cred, method, iat) when is_binary(id) do
    case Repo.one(
           from c in Credential,
             join: a in Approver,
             on: a.id == c.approver_id,
             where:
               c.id == ^cred and c.approver_id == ^id and c.method == ^method and
                 is_nil(c.revoked_at) and is_nil(a.disabled_at),
             select: {a, c.not_before}
         ) do
      {a, nb} when method == "oidc" -> if issued_after?(nb, iat), do: issued_after(a, iat)
      {a, _nb} -> a
      nil -> nil
    end
  end

  defp with_credential(_id, _cred, _method, _iat), do: nil

  defp issued_after(%Approver{not_before: nb} = a, iat), do: if(issued_after?(nb, iat), do: a)
  defp issued_after(nil, _iat), do: nil

  @doc """
  Whether a token issued at `iat` (unix seconds, the identity provider's
  clock) is newer than the revocation time `not_before` (nil: never
  revoked; the healer's clock) by more than the clock skew OIDC validation
  allows (`skew_s`): a provider clock that runs ahead must not make a token
  issued before the revocation look newer. A token issued within that
  margin, or with no `iat`, is not.
  """
  @spec issued_after?(DateTime.t() | nil, term()) :: boolean()
  def issued_after?(nil, _iat), do: true

  def issued_after?(%DateTime{} = nb, iat) when is_integer(iat),
    do:
      DateTime.compare(
        DateTime.add(nb, OIDC.cfg(:skew_s), :second),
        DateTime.from_unix!(iat)
      ) == :lt

  def issued_after?(_nb, _iat), do: false

  @doc """
  Like `issued_after?/2`, for a webhook callback signed at `signed_at`
  (unix seconds, the webhook's clock): newer than `not_before` by more
  than the callback skew (`callback_skew_s`), as a callback is let in that
  far from the healer's clock.
  """
  @spec relayed_after?(DateTime.t() | nil, term()) :: boolean()
  def relayed_after?(nil, _signed_at), do: true

  def relayed_after?(%DateTime{} = nb, signed_at) when is_integer(signed_at),
    do:
      DateTime.compare(
        DateTime.add(nb, Webhook.skew(), :second),
        DateTime.from_unix!(signed_at)
      ) == :lt

  def relayed_after?(_nb, _signed_at), do: false

  @doc """
  Whether an approval `approver` gave at `at` with `credential` through
  `channel` still counts: given after the approver's last revocation
  (`not_before`), and its credential, if any, still active and not revoked
  since. No credential of its own (nil) is how the shell and webhook
  relays sign in; an answer through the API always records one (a token's,
  a linked OIDC subject's, or `"email"` for OIDC by email), so one through
  the API with none was recorded by an older healer and no longer counts.
  """
  @spec approval_holds?(Approver.t(), String.t() | nil, DateTime.t(), String.t() | nil) ::
          boolean()
  def approval_holds?(%Approver{} = a, credential, %DateTime{} = at, channel \\ nil) do
    after?(at, a.not_before) and credential_holds?(a.id, credential, at, channel)
  end

  defp credential_holds?(_id, nil, _at, "api"), do: false
  defp credential_holds?(_id, nil, _at, _channel), do: true
  defp credential_holds?(_id, "email", _at, "api"), do: true

  defp credential_holds?(id, cred, at, _channel) do
    case Repo.get(Credential, cred) do
      %Credential{approver_id: ^id, revoked_at: nil, not_before: nb} -> after?(at, nb)
      _ -> false
    end
  end

  defp after?(_at, nil), do: true
  defp after?(at, nb), do: DateTime.compare(at, nb) == :gt

  defp with_roles(nil, _extra), do: nil
  defp with_roles(a, []), do: a
  defp with_roles(a, extra), do: %{a | roles: Enum.uniq(a.roles ++ extra)}

  @doc "Every approver, enabled or not, by id."
  @spec list() :: [Approver.t()]
  def list, do: Repo.all(from a in Approver, order_by: a.id)

  @doc "Whether `id` is a valid approver id."
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: is_binary(id) and Regex.match?(@id_re, id) and id != "heals"

  @doc """
  Creates or updates an approver: `name:`, `roles:` (`[{scope, role}]` or
  `"scope=role"` strings), `relays:` (webhook ids), and `by:` (who does it,
  for the intent log). An update replaces roles and relays; a disabled or
  revoked approver is enabled again.
  """
  @spec save(String.t(), keyword()) :: {:ok, Approver.t()} | {:error, atom()}
  def save(id, opts) do
    with :ok <- check_id(id),
         {:ok, by} <- by(opts[:by]),
         {:ok, roles} <- parse_roles(opts[:roles] || []),
         {:ok, relays} <- relays(opts[:relays] || []),
         existing = Repo.get(Approver, id),
         :ok <- room(existing) do
      name = LogText.cap(opts[:name] || (existing && existing.name) || id, @name_bytes)

      {:ok, _} =
        IntentLog.append(nil, "approver_saved", %{
          approver: id,
          name: name,
          roles: roles,
          relays: relays,
          by: by
        })

      (existing || %Approver{id: id})
      |> Ecto.Changeset.change(
        name: name,
        roles: roles,
        relays: relays,
        disabled_at: nil,
        revoked_at: nil
      )
      |> Repo.insert_or_update()
    end
  end

  defp check_id(id), do: if(valid_id?(id), do: :ok, else: {:error, :invalid_id})

  defp room(%Approver{}), do: :ok

  defp room(nil) do
    if Repo.aggregate(Approver, :count) < @max_approvers, do: :ok, else: {:error, :too_many}
  end

  @doc false
  def by(by) when is_binary(by) and by != "" and byte_size(by) <= 64,
    do: {:ok, LogText.cap(by, 64)}

  def by(_by), do: {:error, :invalid_by}

  @doc """
  Roles as stored, from `{scope, role}` pairs or `"scope=role"` strings, at
  most #{@max_roles}.
  """
  @spec parse_roles([term()]) :: {:ok, [map()]} | {:error, :invalid_roles}
  def parse_roles(list) when is_list(list) and length(list) <= @max_roles do
    roles = Enum.map(list, &role/1)
    if nil in roles, do: {:error, :invalid_roles}, else: {:ok, Enum.uniq(roles)}
  end

  def parse_roles(_list), do: {:error, :invalid_roles}

  defp role(text) when is_binary(text) do
    case String.split(text, "=", parts: 2) do
      [scope, role] -> role({scope, role})
      _ -> nil
    end
  end

  defp role({scope, role}) when is_binary(scope) and role in @roles do
    cond do
      not Regex.match?(@scope_re, scope) -> nil
      role in ["kill_switch", "policy_reload"] and scope != "*" -> nil
      true -> %{"scope" => scope, "role" => role}
    end
  end

  defp role(%{"scope" => scope, "role" => role}), do: role({scope, role})
  defp role(_other), do: nil

  defp relays(list) when is_list(list) and length(list) <= @max_relays do
    if Enum.all?(list, &(is_binary(&1) and Regex.match?(~r/\A[a-z0-9-]{1,32}\z/, &1))),
      do: {:ok, Enum.uniq(list)},
      else: {:error, :invalid_relays}
  end

  defp relays(_list), do: {:error, :invalid_relays}

  @doc "Disables an approver and revokes its credentials."
  @spec disable(String.t(), keyword()) :: :ok | {:error, atom()}
  def disable(id, opts) do
    with :ok <- check_id(id),
         {:ok, by} <- by(opts[:by]),
         %Approver{} = a <- Repo.get(Approver, id) || {:error, :not_found} do
      {:ok, _} = IntentLog.append(nil, "approver_disabled", %{approver: id, by: by})
      now = DateTime.utc_now()
      a |> Ecto.Changeset.change(disabled_at: now, not_before: now) |> Repo.update!()
      revoke_all(id, now)
      ActiveTokens.changed()
    end
  end

  @doc """
  Issues a personal token for an enabled approver and revokes its older
  ones. The token is returned once and never stored.
  """
  @spec issue_token(String.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def issue_token(id, opts) do
    with {:ok, by} <- by(opts[:by]),
         %Approver{} <- get(id) || {:error, :not_found} do
      cred = :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)
      secret = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
      salt = :crypto.strong_rand_bytes(16)
      iterations = iterations()

      {:ok, _} =
        IntentLog.append(nil, "approver_token_issued", %{approver: id, credential: cred, by: by})

      Repo.transaction(fn ->
        revoke_all(id, DateTime.utc_now(), "token")

        Repo.insert!(%Credential{
          id: cred,
          approver_id: id,
          method: "token",
          hash: derive(secret, salt, iterations),
          salt: salt,
          iterations: iterations
        })
      end)

      ActiveTokens.changed()
      {:ok, "heals_#{cred}_#{secret}"}
    end
  end

  @doc """
  Adds an approver with a personal token made elsewhere (`heals init`),
  given only as its hash: `credential:` (the token's 24 hex digits),
  `salt:` (16 bytes), `hash:` (the 48-byte PBKDF2-HMAC-SHA-384 of the
  token's secret) and `iterations:` (at least `token_iterations`), with
  `save/2`'s `name:`, `roles:` and `by:`.

  Only an approver that doesn't exist yet is added (`{:error, :exists}`
  otherwise), so importing the same file again, at every start, never
  brings back a token or an approver revoked or changed since.
  """
  @spec import_token(String.t(), keyword()) :: {:ok, Approver.t()} | {:error, atom()}
  def import_token(id, opts) do
    with :ok <- check_id(id),
         {:ok, by} <- by(opts[:by]),
         {:ok, cred} <- imported(opts),
         nil <- Repo.get(Approver, id) && {:error, :exists},
         nil <- Repo.get(Credential, cred.id) && {:error, :exists},
         {:ok, a} <- save(id, Keyword.take(opts, [:name, :roles, :by])) do
      {:ok, _} =
        IntentLog.append(nil, "approver_token_issued", %{
          approver: id,
          credential: cred.id,
          by: by,
          imported: true
        })

      Repo.insert!(%Credential{cred | approver_id: id, method: "token"})
      ActiveTokens.changed()
      {:ok, a}
    end
  end

  defp imported(opts) do
    with cred when is_binary(cred) <- opts[:credential],
         true <- Regex.match?(~r/\A[0-9a-f]{24}\z/, cred),
         salt when is_binary(salt) and byte_size(salt) == 16 <- opts[:salt],
         hash when is_binary(hash) and byte_size(hash) == 48 <- opts[:hash],
         n when is_integer(n) and n >= 1 and n <= 10_000_000 <- opts[:iterations],
         true <- n >= iterations() do
      {:ok, %Credential{id: cred, salt: salt, hash: hash, iterations: n}}
    else
      _ -> {:error, :invalid_token}
    end
  end

  @doc """
  Links an OIDC identity to an enabled approver: `issuer:` (exactly as the
  provider is configured) and `subject:` (the `sub` claim). One identity
  belongs to one approver; an approver may have several.
  """
  @spec link_oidc(String.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def link_oidc(id, opts) do
    with :ok <- check_id(id),
         {:ok, by} <- by(opts[:by]),
         {:ok, subject} <- oidc_subject(opts[:issuer], opts[:subject]),
         %Approver{} <- get(id) || {:error, :not_found} do
      existing =
        Repo.one(from c in Credential, where: c.method == "oidc" and c.subject == ^subject)

      link(existing, id, subject, by)
    end
  end

  defp link(%Credential{approver_id: id, revoked_at: nil} = c, id, _subject, _by), do: {:ok, c.id}
  defp link(%Credential{revoked_at: nil}, _id, _subject, _by), do: {:error, :subject_taken}

  # New, or a revoked link given (back) to this approver. Its `not_before`
  # stays: tokens issued before it was revoked don't work again.
  defp link(existing, id, subject, by) do
    cred = existing_or_new(existing)

    {:ok, _} =
      IntentLog.append(nil, "approver_oidc_linked", %{
        approver: id,
        credential: cred,
        subject: subject,
        by: by
      })

    if existing,
      do: existing |> Ecto.Changeset.change(approver_id: id, revoked_at: nil) |> Repo.update!(),
      else: Repo.insert!(%Credential{id: cred, approver_id: id, method: "oidc", subject: subject})

    ActiveTokens.changed()
    {:ok, cred}
  end

  defp existing_or_new(%Credential{id: id}), do: id
  defp existing_or_new(nil), do: :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)

  # "<issuer>|<sub>", at most 255 bytes (the column), printable.
  defp oidc_subject(issuer, sub) when is_binary(issuer) and is_binary(sub) do
    subject = issuer <> "|" <> sub

    cond do
      match?({:error, _}, HTTP.allowed(issuer)) -> {:error, :invalid_issuer}
      not subject_text?(sub) -> {:error, :invalid_subject}
      byte_size(subject) > 255 -> {:error, :too_long}
      true -> {:ok, subject}
    end
  end

  defp oidc_subject(_issuer, _sub), do: {:error, :invalid_subject}

  @doc """
  Whether `sub` may be an OIDC subject here: valid UTF-8 of 1 to 255 bytes
  with no control character (no NUL, newline or DEL), which a text column
  and a log line both take as it is.
  """
  @spec subject_text?(term()) :: boolean()
  def subject_text?(sub) when is_binary(sub) and sub != "" and byte_size(sub) <= 255,
    do: String.valid?(sub) and not Regex.match?(~r/[\x{0}-\x{1f}\x{7f}-\x{9f}]/u, sub)

  def subject_text?(_sub), do: false

  @doc """
  The enabled approver an OIDC identity is linked to:
  `{:ok, approver, credential_id}` or `:error`. A subject `link_oidc/2`
  would refuse (empty, not printable, too long) is never looked up, and a
  lookup that fails is `:error`. With `iat` (the token's, unix seconds),
  only for a token issued after the last revocation of the link and of the
  approver (`issued_after?/2`).
  """
  @spec oidc_approver(String.t(), term(), integer() | :any) ::
          {:ok, Approver.t(), String.t()} | :error
  def oidc_approver(issuer, sub, iat \\ :any)

  def oidc_approver(issuer, sub, iat) when is_binary(issuer) and is_binary(sub) do
    with {:ok, subject} <- oidc_subject(issuer, sub),
         {:ok, a, c} <- linked_approver(subject),
         true <-
           iat == :any or (issued_after?(c.not_before, iat) and issued_after?(a.not_before, iat)) do
      {:ok, a, c.id}
    else
      _ -> :error
    end
  end

  def oidc_approver(_issuer, _sub, _iat), do: :error

  defp linked_approver(subject) do
    found =
      Repo.one(
        from c in Credential,
          join: a in Approver,
          on: a.id == c.approver_id,
          where:
            c.method == "oidc" and c.subject == ^subject and is_nil(c.revoked_at) and
              is_nil(a.disabled_at),
          select: {c, a}
      )

    case found do
      {c, a} -> {:ok, a, c}
      nil -> :error
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error, ArgumentError] -> :error
  end

  @doc """
  Revokes every credential of an approver (personal tokens and OIDC links)
  and marks it revoked, so OIDC sign-in by email and webhook relays stop
  too, until `save/2`.
  """
  @spec revoke(String.t(), keyword()) :: :ok | {:error, atom()}
  def revoke(id, opts) do
    with :ok <- check_id(id),
         {:ok, by} <- by(opts[:by]),
         %Approver{} <- Repo.get(Approver, id) || {:error, :not_found} do
      {:ok, _} = IntentLog.append(nil, "approver_tokens_revoked", %{approver: id, by: by})
      now = DateTime.utc_now()

      Repo.transaction(fn ->
        Repo.update_all(from(a in Approver, where: a.id == ^id),
          set: [revoked_at: now, not_before: now]
        )

        revoke_all(id, now)
      end)

      ActiveTokens.changed()
    end
  end

  defp revoke_all(id, now),
    do:
      Repo.update_all(
        from(c in Credential, where: c.approver_id == ^id and is_nil(c.revoked_at)),
        set: [revoked_at: now, not_before: now]
      )

  defp revoke_all(id, now, method),
    do:
      Repo.update_all(
        from(c in Credential,
          where: c.approver_id == ^id and c.method == ^method and is_nil(c.revoked_at)
        ),
        set: [revoked_at: now, not_before: now]
      )

  @doc "Active credentials of an approver (no secrets)."
  @spec credentials(String.t()) :: [Credential.t()]
  def credentials(id),
    do:
      Repo.all(
        from c in Credential,
          where: c.approver_id == ^id and is_nil(c.revoked_at),
          order_by: c.inserted_at
      )

  @doc """
  The approver a bearer token belongs to, by every configured identity
  method in turn: `{:ok, approver, auth}` (`auth`: `credential:`,
  `method:`, and what else the method says, such as `issuer:`) or `:error`.
  """
  @spec authenticate(String.t()) :: {:ok, Approver.t(), map()} | :error
  def authenticate(bearer) when is_binary(bearer) and bearer != "" do
    methods = Application.get_env(:healer, :approvals, [])[:identities] || [__MODULE__.Token]

    Enum.reduce_while(methods, :error, fn m, :error ->
      case m.authenticate(bearer) do
        {:ok, _a, %{credential: c, method: m}} = ok when is_binary(c) and is_binary(m) ->
          {:halt, ok}

        _ ->
          {:cont, :error}
      end
    end)
  end

  def authenticate(_bearer), do: :error

  @doc false
  # The token method (`Healer.Approvals.Approvers.Token` delegates here).
  def token_authenticate(bearer) do
    case Regex.run(@token_re, bearer) do
      [_, cred, secret] -> check_token(cred, secret)
      _ -> :error
    end
  end

  defp check_token(cred, secret) do
    found =
      Repo.one(
        from c in Credential,
          join: a in Approver,
          on: a.id == c.approver_id,
          where:
            c.id == ^cred and c.method == "token" and is_nil(c.revoked_at) and
              is_nil(a.disabled_at),
          select: {c, a}
      )

    case found do
      {c, a} ->
        if Plug.Crypto.secure_compare(derive(secret, c.salt, c.iterations), c.hash),
          do: {:ok, a, %{credential: c.id, method: "token"}},
          else: :error

      # No key derivation for a credential id that doesn't exist (or was
      # revoked): a wrong token costs at most one derivation, and only for
      # an active id. The time does say whether an id is active, but the id
      # is not the secret: 96 random bits, and knowing one gets nobody
      # closer to the token's 256-bit secret.
      nil ->
        :error
    end
  end

  @doc """
  What a bearer says before any key derivation: `{:ok, credential_id}` for a
  personal token naming an active credential of an enabled approver,
  `:unknown` for a personal token naming none, `:not_token` for anything
  else. The approvals API uses it to spend no derivation on a locked-out
  address's guesses.
  """
  @spec token_credential(String.t()) :: {:ok, String.t()} | :unknown | :not_token
  def token_credential(bearer) when is_binary(bearer) do
    with [_, cred, _secret] <- Regex.run(@token_re, bearer) || :not_token,
         true <- active_token?(cred) || :unknown do
      {:ok, cred}
    end
  end

  def token_credential(_bearer), do: :not_token

  @doc """
  The credential id a bearer names if it has a personal token's form, read
  from the bearer alone (no lookup): `{:ok, id}` or `:not_token`.
  """
  @spec token_id(term()) :: {:ok, String.t()} | :not_token
  def token_id(bearer) when is_binary(bearer) do
    case Regex.run(@token_re, bearer) do
      [_, cred, _secret] -> {:ok, cred}
      _ -> :not_token
    end
  end

  def token_id(_bearer), do: :not_token

  defp active_token?(cred),
    do:
      Repo.exists?(
        from c in Credential,
          join: a in Approver,
          on: a.id == c.approver_id,
          where:
            c.id == ^cred and c.method == "token" and is_nil(c.revoked_at) and
              is_nil(a.disabled_at)
      )

  defp derive(secret, salt, iterations),
    do: :crypto.pbkdf2_hmac(:sha384, secret, salt, iterations, 48)

  defp iterations,
    do: Application.get_env(:healer, :approvals, [])[:token_iterations] || @iterations

  @doc "The approver's roles for a patient."
  @spec roles_for(Approver.t(), String.t()) :: MapSet.t(String.t())
  def roles_for(%Approver{roles: roles}, patient) do
    roles
    |> Enum.filter(&scope_matches?(&1["scope"], patient))
    |> MapSet.new(& &1["role"])
  end

  @doc """
  Whether an approver may `:view`, `:approve` or `:deny` the patient's
  requests, see its security freeze (`:see_freeze`: any of `approve`,
  `deny`, `lift_freeze`) or lift it (`:lift_freeze`).
  """
  @spec may?(Approver.t(), :view | :approve | :deny | :see_freeze | :lift_freeze, String.t()) ::
          boolean()
  def may?(a, :approve, patient), do: "approve" in roles_for(a, patient)
  def may?(a, :lift_freeze, patient), do: "lift_freeze" in roles_for(a, patient)

  def may?(a, :see_freeze, patient) do
    roles = roles_for(a, patient)
    "approve" in roles or "deny" in roles or "lift_freeze" in roles
  end

  def may?(a, action, patient) when action in [:view, :deny] do
    roles = roles_for(a, patient)
    "approve" in roles or "deny" in roles
  end

  @doc "Whether the approver holds the kill switch role."
  @spec kill_switch?(Approver.t()) :: boolean()
  def kill_switch?(%Approver{roles: roles}),
    do: Enum.any?(roles, &(&1["role"] == "kill_switch" and &1["scope"] == "*"))

  @doc "Whether the approver may reload the policy file (scope `*`)."
  @spec policy_reload?(Approver.t()) :: boolean()
  def policy_reload?(%Approver{roles: roles}),
    do: Enum.any?(roles, &(&1["role"] == "policy_reload" and &1["scope"] == "*"))

  @doc """
  Whether a patient glob covers a patient: `*` is any run of characters, and
  `name/*` also covers `name`.
  """
  @spec scope_matches?(String.t(), String.t()) :: boolean()
  def scope_matches?(scope, patient) when is_binary(scope) and is_binary(patient) do
    base = String.replace_suffix(scope, "/*", "")

    (String.ends_with?(scope, "/*") and base == patient) or
      Regex.match?(glob(scope), patient)
  end

  def scope_matches?(_scope, _patient), do: false

  defp glob(scope) do
    body = scope |> Regex.escape() |> String.replace("\\*", ".*")
    Regex.compile!("\\A" <> body <> "\\z", "s")
  end
end

defmodule Healer.Approvals.Approvers.Token do
  @moduledoc "Identity method: personal tokens (`Healer.Approvals.Approvers`)."

  @spec authenticate(String.t()) :: {:ok, Healer.Approvals.Approver.t(), map()} | :error
  defdelegate authenticate(bearer), to: Healer.Approvals.Approvers, as: :token_authenticate
end
