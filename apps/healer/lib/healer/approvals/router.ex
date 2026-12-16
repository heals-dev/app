defmodule Healer.Approvals.Router do
  @moduledoc """
  The approvals API (`Healer.Approvals.Transport` starts it):

    * `GET /healthz`
    * `GET /v1/whoami`: the approver the token belongs to, and its roles
    * `GET /v1/approvals[?patient=<name>]`: pending requests the approver may see
      (`approvals`, at most 200, taken in turn from each patient), with
      `total` (how many it may see) and `truncated` (whether some were left out)
    * `GET /v1/approvals/<id>`: one request
    * `POST /v1/approvals/<id>/approve`: `{"steps_hash": "...", "reason": "..."}`.
      `steps_hash` is required: the hash of the steps the approver was shown.
      `200` with `state`: `approved` (the treatment starts), `pending` with
      `remaining` (more approvals needed), or `queued` (approved; the
      patient's executor is busy with another treatment, and this one starts
      once it is free, after the gate's checks again). Past the queue's bound
      per patient: `409` `queue_full`, and the approval is not recorded
    * `POST /v1/approvals/<id>/deny`: `{"reason": "...", "steps_hash": "..."}`;
      a reason is required
    * `GET /v1/freezes`: the security freezes in force (`freezes`: `patient`,
      `incident`, `frozen_at`) of the patients the approver may see one of
      (a role `approve`, `deny` or `lift_freeze` for it)
    * `POST /v1/freezes/<patient>/lift`: `{"reason": "..."}` (required), for
      the `lift_freeze` role on the patient: its treatments may run without
      people again (`Healer.Healing.Security.lift/2`). `200` with
      `lifted: true`; `404` if the patient isn't frozen or the approver may
      not see it
    * `POST /v1/approvals/<id>/approve` may carry `"grant": {"until": ISO
      8601, "max_heals": n}`: this approver asks for a case grant ("act
      yourself next time", `Healer.Grants`); it is made when every approval
      the request needs asked for one
    * `GET /v1/grants`: the grants of patients the approver may see;
      `GET /v1/grants/<id>`: one, with its `digest` (what was done under it)
    * `POST /v1/grants`: a window grant (`patients`, `remedies`,
      `max_level`, `forward_only`, `until`, `max_heals`, `proposers`,
      `reason`), for the approve role on every patient it covers; `201`.
      One that needs two signers is `awaiting_signer` until
      `POST /v1/grants/<id>/sign` by another approver
    * `POST /v1/grants/<id>/revoke`: `{"reason": "..."}` (required): ends it
      at once
    * `POST /v1/kill-switch`: `{"on": true | false}`, for the `kill_switch`
      role; switching it on revokes every grant
    * `POST /v1/policy/reload`: `{}`, for the `policy_reload` role: the
      healer reads its signed policy file again
      (`Healer.Healing.PolicyFile.reload/1`). `200` with `reloaded` (or
      `false`: the same bytes as the policy in force), its `sha256`,
      `signed_by` and counts; `409` `policy_refused` with the `reason`,
      and the policy in force kept
    * `POST /v1/webhooks/<id>/callback`: a webhook relaying a named approver's
      answer, signed (`Healer.Approvals.Webhook`); no bearer token

  Everything else needs `Authorization: Bearer <token>`: a personal token,
  or an OIDC ID token when `Healer.Approvals.OIDC` is among the identity
  methods (`Healer.Approvals.Approvers`). A request the approver has no role for is
  answered `404`, as if it did not exist.

  Limits: a token bucket per remote address (IPv4, or an IPv6 /64, as
  `Healer.HTTP.Listener` counts connections; behind a trusted proxy, the
  client's address from its forwarding header, `Healer.HTTP.Forwarded`)
  for every request. When it is
  empty, a personal token naming an active credential still gets through
  within that credential's bucket for the address (whether the id is
  active is read from memory, `Healer.Approvals.ActiveTokens`, so made-up
  ids use up nothing a real credential needs), an OIDC token whose signature
  holds under a key already held within its identity's bucket for the
  address (an unproven one is refused, whatever it claims; the signature
  checks are bounded per address and in all, and past those bounds a few
  at a time still run, so forged tokens can't lock out a valid one), and a
  callback for a configured webhook only if its signature holds; and one per
  token; failed tokens are counted per address (the same IPv4 or /64,
  `Healer.Ingest.Throttle`):
  past 10 in a minute, further wrong tokens get `429`, before any key
  derivation. A personal token naming no active credential costs no key
  derivation at all. Bodies are at most
  #{16_384} bytes of JSON.
  """
  use Plug.Router

  alias Healer.Approvals
  alias Healer.Approvals.{ActiveTokens, Approvers, Channel, OIDC, Webhook}
  alias Healer.Grants
  alias Healer.Healing
  alias Healer.Healing.{PolicyFile, Security}
  alias Healer.HTTP.{Close, Deadline, Forwarded, Listener, Watchdog}
  alias Healer.Ingest.Throttle

  @max_body 16_384

  plug Healer.HTTP.Close
  plug Forwarded, :approvals_api
  plug Deadline, :approvals_api
  plug :match
  plug :limit_address
  plug :dispatch

  # The connection's next request has a deadline of its own, and a request
  # through a trusted proxy gives back its client's share.
  @impl Plug
  def call(conn, opts) do
    super(conn, opts)
  after
    Forwarded.release()
    Watchdog.rearm()
  end

  get "/healthz" do
    send_resp(conn, 200, "ok")
  end

  get "/v1/whoami" do
    authed(conn, fn conn, a, auth ->
      json(conn, 200, %{
        id: a.id,
        name: a.name,
        roles: a.roles,
        relays: a.relays,
        auth: Map.take(auth, [:method, :issuer, :subject, :via]),
        kill_switch: Application.fetch_env!(:healer, :healing)[:kill_switch] == true
      })
    end)
  end

  get "/v1/approvals" do
    authed(conn, fn conn, a, _auth ->
      conn = fetch_query_params(conn)
      patient = conn.query_params["patient"]
      patient = if is_binary(patient) and patient != "", do: patient

      {list, total} = Approvals.pending_page(a, patient)

      json(conn, 200, %{
        approvals: Enum.map(list, &Approvals.present/1),
        total: total,
        truncated: total > length(list)
      })
    end)
  end

  get "/v1/approvals/:id" do
    authed(conn, fn conn, a, _auth ->
      case visible(id, a) do
        nil -> error(conn, :not_found)
        r -> json(conn, 200, Approvals.present(r))
      end
    end)
  end

  post "/v1/approvals/:id/approve" do
    answer(conn, id, :approve)
  end

  post "/v1/approvals/:id/deny" do
    answer(conn, id, :deny)
  end

  get "/v1/freezes" do
    authed(conn, fn conn, a, _auth ->
      freezes =
        for f <- Security.frozen(), Approvers.may?(a, :see_freeze, f.patient) do
          %{patient: f.patient, incident: f.incident_id, frozen_at: f.frozen_at}
        end

      json(conn, 200, %{freezes: freezes})
    end)
  end

  post "/v1/freezes/:patient/lift" do
    authed(conn, fn conn, a, auth ->
      with {:ok, %{} = params, conn} <- body(conn),
           {:ok, reason} <- lift_reason(params["reason"]),
           # Read again once the body is in (see the kill switch).
           %{} = a <-
             Approvers.current(a.id, auth, auth[:group_roles] || []) || {:error, :forbidden},
           true <- Approvers.may?(a, :see_freeze, patient) || {:error, :not_found},
           true <- Approvers.may?(a, :lift_freeze, patient) || {:error, :forbidden},
           :ok <- Security.lift(patient, by: a.id, reason: reason) do
        json(conn, 200, %{patient: patient, lifted: true})
      else
        {:ok, _, conn} -> error(conn, :invalid)
        {:error, :not_frozen} -> error(conn, :not_found)
        {:error, :invalid_by} -> error(conn, :forbidden)
        {:error, why, conn} -> error(conn, why)
        {:error, why} -> error(conn, why)
      end
    end)
  end

  defp lift_reason(r) when is_binary(r) and r != "" and byte_size(r) <= 1_000, do: {:ok, r}
  defp lift_reason(_r), do: {:error, :reason_required}

  get "/v1/grants" do
    authed(conn, fn conn, a, _auth ->
      json(conn, 200, %{grants: Enum.map(Grants.list(a), &Grants.present/1)})
    end)
  end

  get "/v1/grants/:id" do
    authed(conn, fn conn, a, _auth ->
      case Grants.get(id, a) do
        nil -> error(conn, :not_found)
        g -> json(conn, 200, Map.put(Grants.present(g), :digest, Grants.digest(g)))
      end
    end)
  end

  post "/v1/grants" do
    authed(conn, fn conn, a, auth ->
      with {:ok, %{} = params, conn} <- body(conn),
           %{} = a <-
             Approvers.current(a.id, auth, auth[:group_roles] || []) || {:error, :forbidden},
           {:ok, g} <- Grants.create(params, a, auth) do
        json(conn, 201, Grants.present(g))
      else
        {:ok, _, conn} -> error(conn, :invalid)
        {:error, why, conn} -> error(conn, why)
        {:error, why} -> error(conn, why)
      end
    end)
  end

  post "/v1/grants/:id/sign" do
    authed(conn, fn conn, a, auth ->
      with {:ok, %{}, conn} <- body(conn),
           %{} = a <-
             Approvers.current(a.id, auth, auth[:group_roles] || []) || {:error, :forbidden},
           %{} <- Grants.get(id, a) || {:error, :not_found},
           {:ok, g} <- Grants.sign(id, a, auth) do
        json(conn, 200, Grants.present(g))
      else
        {:ok, _, conn} -> error(conn, :invalid)
        {:error, why, conn} -> error(conn, why)
        {:error, why} -> error(conn, why)
      end
    end)
  end

  post "/v1/grants/:id/revoke" do
    authed(conn, fn conn, a, auth ->
      with {:ok, %{} = params, conn} <- body(conn),
           %{} = a <-
             Approvers.current(a.id, auth, auth[:group_roles] || []) || {:error, :forbidden},
           {:ok, g} <- Grants.revoke(id, a, params["reason"]) do
        json(conn, 200, Grants.present(g))
      else
        {:ok, _, conn} -> error(conn, :invalid)
        {:error, why, conn} -> error(conn, why)
        {:error, why} -> error(conn, why)
      end
    end)
  end

  post "/v1/kill-switch" do
    authed(conn, fn conn, a, auth ->
      with {:ok, %{"on" => on?}, conn} when is_boolean(on?) <- body(conn),
           # Read again once the body is in: it can arrive long after the
           # token was checked, and the approver may be revoked meanwhile.
           %{} = a <-
             Approvers.current(a.id, auth, auth[:group_roles] || []) || {:error, :forbidden},
           true <- Approvers.kill_switch?(a) || {:error, :forbidden},
           :ok <- Healing.kill_switch(on?, by: a.id, channel: "api") do
        json(conn, 200, %{kill_switch: on?})
      else
        {:ok, _, conn} -> error(conn, :invalid)
        {:error, why, conn} -> error(conn, why)
        {:error, why} -> error(conn, why)
      end
    end)
  end

  post "/v1/policy/reload" do
    authed(conn, fn conn, a, auth ->
      with {:ok, %{}, conn} <- body(conn),
           %{} = a <-
             Approvers.current(a.id, auth, auth[:group_roles] || []) || {:error, :forbidden},
           true <- Approvers.policy_reload?(a) || {:error, :forbidden} do
        case PolicyFile.reload(by: a.id, channel: "api") do
          {:ok, outcome, s} ->
            json(conn, 200, %{
              reloaded: outcome == :reloaded,
              file: s.file,
              sha256: s.sha256,
              signed_by: s.signed_by,
              key_id: s.key_id,
              runbooks: s.runbooks,
              security_signals: s.security_signals,
              modes: s.modes,
              quiet_after_ms: s.quiet_after_ms
            })

          {:error, why} ->
            json(conn, 409, %{error: "policy_refused", reason: why})
        end
      else
        {:ok, _, conn} -> error(conn, :invalid)
        {:error, why, conn} -> error(conn, why)
        {:error, why} -> error(conn, why)
      end
    end)
  end

  # Before the signature is checked, a callback spends only its remote
  # address's bucket (`limit_address/2`), so unsigned requests can't drain
  # a webhook's; the webhook's own bucket is spent once the signature holds.
  # Past the address's bucket, a callback for a configured webhook still
  # has its signature checked, and gets through only if it holds.
  post "/v1/webhooks/:webhook/callback" do
    callback(conn, webhook)
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  defp callback(conn, webhook) do
    signature =
      case get_req_header(conn, "heals-signature") do
        [sig] -> sig
        _ -> ""
      end

    with {:ok, %{} = params, conn} <- body(conn),
         {:ok, answer} <-
           Webhook.verify(%{webhook: webhook, signature: signature, params: params}),
         1 <- take_rate({:approvals_hook, webhook}, :approvals),
         {:ok, result} <- Healing.decide(answer) do
      json(conn, 200, result)
    else
      0 -> too_many(conn)
      {:ok, _, conn} -> error(conn, :invalid)
      {:error, why, conn} -> refused(conn, why)
      {:error, why} -> refused(conn, why)
    end
  end

  # A callback let in past its address's bucket only to be verified.
  defp refused(%{private: %{heals_verify_only: true}} = conn, _why), do: too_many(conn)
  defp refused(conn, why), do: error(conn, why)

  # One request per remote address within its bucket, before anything else
  # is read. Several people can share an address (a proxy or tunnel in
  # front of the loopback listener), so an empty address bucket doesn't stop
  # a personal token naming an active credential: that request spends the
  # credential's own guess bucket from this address instead (no key
  # derivation to find out), and `authed/2` then checks it as usual. An OIDC
  # token does the same with its own identity's bucket, once its signature
  # holds under a key already held (`fallback_key/2`, which bounds those
  # checks); one that proves nothing is refused. A callback for a configured webhook is let in to
  # have its signature checked, answered 429 unless it holds. Clients
  # without a credential can't drain those, so they can't lock real
  # approvers or webhooks out of the kill switch, approvals and denials.
  @doc false
  def limit_address(%{request_path: "/healthz"} = conn, _opts), do: conn

  def limit_address(conn, _opts) do
    addr = address(conn)
    key = {:approvals_addr, addr}

    cond do
      Throttle.take(key, 1, rate(:per_address_per_second), rate(:per_address_burst), :open) == 1 ->
        conn

      credential_may_pass?(bearer(conn), addr) ->
        conn

      callback_for_webhook?(conn) ->
        put_private(conn, :heals_verify_only, true)

      true ->
        too_many(conn) |> halt()
    end
  end

  defp credential_may_pass?(bearer, addr) do
    case fallback_key(bearer, addr) do
      {:ok, key} -> take_rate({:approvals_guess, key, addr}, :open) == 1
      :error -> false
    end
  end

  # The key of the bucket a request past its address's limit may spend
  # instead, proven before any credential's bucket is charged:
  #
  #   * an OIDC token: its own identity, once its signature holds under a
  #     key already held and its claims hold (`OIDC.proven_subject/2`: no
  #     fetch, no database). A forged or unsigned token naming someone
  #     proves nothing and spends nothing of theirs: it is refused here.
  #     The signature checks are bounded (`oidc_key/2`).
  #   * a personal token: its credential id, 96 random bits no one can
  #     guess, once it is known to name an active credential: read from
  #     the set of active token ids held in memory
  #     (`Healer.Approvals.ActiveTokens`), with no bucket that made-up ids
  #     could drain before a real credential's turn and no database lookup
  #     per request (a miss reloads the set at most once a second in all).
  defp fallback_key(bearer, addr) do
    case Approvers.token_id(bearer) do
      :not_token -> oidc_key(bearer, addr)
      {:ok, cred} -> if ActiveTokens.active?(cred), do: {:ok, cred}, else: :error
    end
  end

  # An OIDC token past its address's limit costs a signature check. A token
  # this API already proved (its hash kept on sign-in) is not checked again
  # (its claims are). Any other's failed check is charged to a bucket of
  # its address (of the identity it claims at that address, when that
  # identity signed in since the start or an active OIDC link names it,
  # so forged tokens naming others don't use up the approver's) and to one
  # bucket for all addresses (`failed_proofs_*`). While those have room,
  # the token is checked outright; once they are empty, it is still
  # checked, but only a few such checks run at once in all
  # (`unproven_checks_at_once`, waiting up to `unproven_checks_wait_ms` for
  # a turn). So forged tokens can't make the healer verify signatures
  # without bound, and draining the buckets (chosen from claims no one has
  # checked yet) doesn't refuse a valid token: it waits its turn, and only
  # a token whose signature holds gets through.
  defp oidc_key(bearer, addr) do
    if Throttle.known?(proved_key(bearer), :approvals),
      do: oidc_proven(OIDC.proven_subject(bearer, signed: true)),
      else: oidc_check(bearer, proof_buckets(OIDC.claimed_subject(bearer), addr))
  end

  defp oidc_check(bearer, buckets) do
    room? = Enum.all?(buckets, fn {key, class, r, b} -> Throttle.room?(key, r, b, class) end)

    case check_signature(bearer, room?) do
      {:ok, _key} = ok ->
        ok

      :busy ->
        :error

      :error ->
        Enum.each(buckets, fn {key, class, r, b} -> Throttle.take(key, 1, r, b, class) end)
        :error
    end
  end

  defp check_signature(bearer, true), do: oidc_proven(OIDC.proven_subject(bearer))

  defp check_signature(bearer, false) do
    Throttle.slot(
      :approvals_unproven_checks,
      rate(:unproven_checks_at_once),
      rate(:unproven_checks_wait_ms),
      fn -> check_signature(bearer, true) end
    )
  end

  defp oidc_proven({:ok, subject}), do: {:ok, {:oidc, subject}}
  defp oidc_proven(:error), do: :error

  defp proof_buckets(claimed, addr) do
    {r, b} = {rate(:failed_proofs_per_second), rate(:failed_proofs_burst)}

    own =
      with {:ok, identity} <- claimed,
           true <- signed_in_or_linked?(identity) do
        {:approvals_proofs, identity, addr}
      else
        _ -> {:approvals_proofs, addr}
      end

    [
      {own, :open, r, b},
      {:approvals_proofs, :approvals, rate(:failed_proofs_total_per_second),
       rate(:failed_proofs_total_burst)}
    ]
  end

  # An identity that signed in since the start, or that an active OIDC link
  # names (Healer.Approvals.ActiveTokens): its failed proofs are its own, so
  # forged tokens naming nobody can't use up what a linked approver needs,
  # also before that approver's first sign-in.
  defp signed_in_or_linked?(identity),
    do:
      Throttle.known?({:approvals_signed_in, identity}, :approvals) or
        ActiveTokens.oidc_linked?(identity)

  # An approver signed in with an OIDC token: the token's hash and its
  # identity are kept (in the approvals API's own bucket table, which only
  # proven approvers and webhooks fill) for `oidc_key/2`.
  defp signed_in(bearer, %{method: "oidc", issuer: issuer, subject: subject}) do
    Throttle.take(proved_key(bearer), 0, 1, 1, :approvals)
    Throttle.take({:approvals_signed_in, issuer <> "|" <> subject}, 0, 1, 1, :approvals)
  end

  defp signed_in(bearer, %{method: "token"}),
    do: Throttle.take(proved_key(bearer), 0, 1, 1, :approvals)

  defp signed_in(_bearer, _auth), do: :ok

  defp callback_for_webhook?(%{method: "POST", path_info: ["v1", "webhooks", id, "callback"]}),
    do: Webhook.answering(id) != nil

  defp callback_for_webhook?(_conn), do: false

  defp answer(conn, id, decision) do
    authed(conn, fn conn, a, auth ->
      with %{} <- visible(id, a) || {:error, :not_found},
           {:ok, %{} = p, conn} <- body(conn),
           :ok <- needs_hash(decision, p),
           {:ok, grant} <- grant_asked(decision, p["grant"]),
           {:ok, answer} <-
             Channel.API.verify(%{
               approver: a,
               auth: auth,
               request_id: id,
               decision: decision,
               steps_hash: str(p["steps_hash"]),
               reason: str(p["reason"])
             }),
           {:ok, result} <- Healing.decide(Map.put(answer, :grant, grant)) do
        json(conn, 200, result)
      else
        {:ok, _, conn} -> error(conn, :invalid)
        {:error, why, conn} -> error(conn, why)
        {:error, why} -> error(conn, why)
      end
    end)
  end

  # A case grant asked with an approval: only with an approval.
  defp grant_asked(_decision, nil), do: {:ok, nil}
  defp grant_asked(:approve, g), do: Grants.asked(g)
  defp grant_asked(:deny, _g), do: {:error, :invalid_grant}

  defp needs_hash(:approve, %{"steps_hash" => h}) when is_binary(h) and h != "", do: :ok
  defp needs_hash(:approve, _p), do: {:error, :steps_hash_required}
  defp needs_hash(:deny, _p), do: :ok

  defp str(s) when is_binary(s), do: s
  defp str(_), do: nil

  defp visible(id, a) do
    case Approvals.get(id) do
      nil -> nil
      r -> if Approvers.may?(a, :view, r.patient), do: r
    end
  end

  # The approver behind the bearer token (a personal token or an OIDC
  # token), within its credential's bucket; 401 for a wrong token (counted
  # per address, 429 past the limit).
  #
  # The lockout is checked before any key derivation: from a locked-out
  # address, a personal token naming no active credential is refused
  # without deriving anything, and one naming an active credential spends
  # a bucket of guesses at that credential from that address first, so
  # guesses there cost at most the bucket's derivations (a valid token
  # still gets through). The credential's own bucket is spent only once
  # the token is proven: unproven guesses never use up its approver's
  # allowance.
  defp authed(conn, fun) do
    addr = address(conn)
    peer = {:approvals, addr}
    bearer = bearer(conn)

    if Throttle.blocked?(peer) and not may_try?(bearer, addr),
      do: send_resp(conn, 429, "too many failed attempts"),
      else: authed(conn, peer, bearer, fun)
  end

  defp may_try?(bearer, ip) do
    case Approvers.token_credential(bearer) do
      :not_token -> true
      :unknown -> false
      {:ok, cred} -> take_rate({:approvals_guess, cred, ip}, :open) == 1
    end
  end

  defp take_token(cred), do: take_rate({:approvals_token, cred}, :approvals)

  defp take_rate(key, class),
    do: Throttle.take(key, 1, rate(:per_token_per_second), rate(:per_token_burst), class)

  defp authed(conn, peer, bearer, fun) do
    case authenticate(bearer) do
      {:ok, a, auth, charged?} ->
        signed_in(bearer, auth)

        if charged? or take_token(auth.credential) == 1,
          do: fun.(conn, a, auth),
          else: too_many(conn)

      :too_many ->
        too_many(conn)

      :error ->
        if Throttle.blocked?(peer) do
          send_resp(conn, 429, "too many failed attempts")
        else
          Throttle.failed(peer)
          error(conn, :unauthorized)
        end
    end
  end

  # A personal token costs a key derivation (PBKDF2), which no limit per
  # address bounds across addresses. A token this API already proved (its
  # hash kept on sign-in) spends its credential's bucket before the
  # derivation, so whoever holds it gets no more derivations than that
  # bucket from any number of addresses. And every derivation runs in one
  # of a few slots for all addresses (`token_checks_at_once`, waiting up to
  # `token_checks_wait_ms` for a turn, else 429), so tokens not proven yet
  # (a first use, or a wrong secret for an active id) can't keep more than
  # those slots' cores busy either. `charged?`: the bucket was spent here.
  defp authenticate(bearer) do
    case Approvers.token_id(bearer) do
      :not_token ->
        with {:ok, a, auth} <- Approvers.authenticate(bearer), do: {:ok, a, auth, false}

      {:ok, cred} ->
        proved? = Throttle.known?(proved_key(bearer), :approvals)

        if proved? and take_token(cred) == 0,
          do: :too_many,
          else: derive(bearer, proved?)
    end
  end

  defp derive(bearer, charged?) do
    Throttle.slot(
      :approvals_token_checks,
      rate(:token_checks_at_once),
      rate(:token_checks_wait_ms),
      fn -> Approvers.authenticate(bearer) end
    )
    |> case do
      {:ok, a, auth} -> {:ok, a, auth, charged?}
      :busy -> :too_many
      :error -> :error
    end
  end

  defp proved_key(bearer), do: {:approvals_proved, :crypto.hash(:sha256, bearer)}

  # The address every limit here counts under: IPv4, or an IPv6 /64, as
  # the listener counts connections (`Healer.HTTP.Listener.address/1`), so
  # one host changing addresses within its /64 gets no fresh buckets.
  defp address(conn), do: Listener.address(conn.remote_ip)

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> token
      _ -> ""
    end
  end

  # The body, within the request's deadline (`Healer.HTTP.Deadline`): what
  # it authorises was checked when the headers came in.
  defp body(conn) do
    case read_body(conn, length: @max_body, read_length: @max_body) do
      {:ok, raw, conn} ->
        conn = Close.read(conn)

        cond do
          Deadline.passed?(conn) -> {:error, :request_timeout, conn}
          raw == "" -> {:ok, %{}, conn}
          true -> json_body(raw, conn)
        end

      {:more, _, conn} ->
        {:error, :too_large, conn}

      {:error, _} ->
        {:error, :invalid, conn}
    end
  end

  defp json_body(raw, conn) do
    case Jason.decode(raw) do
      {:ok, decoded} -> {:ok, decoded, conn}
      {:error, _} -> {:error, :invalid, conn}
    end
  end

  @rate_defaults [
    per_address_per_second: 10,
    per_address_burst: 30,
    per_token_per_second: 5,
    per_token_burst: 20,
    failed_proofs_per_second: 2,
    failed_proofs_burst: 10,
    failed_proofs_total_per_second: 20,
    failed_proofs_total_burst: 50,
    unproven_checks_at_once: 1,
    unproven_checks_wait_ms: 1_000,
    token_checks_at_once: 2,
    token_checks_wait_ms: 2_000
  ]

  defp rate(key) do
    rates = Application.get_env(:healer, :approvals_api, [])[:rate_limit] || []
    Keyword.get(rates, key, @rate_defaults[key])
  end

  defp too_many(conn) do
    conn |> put_resp_header("retry-after", "1") |> send_resp(429, "too many requests")
  end

  @statuses %{
    unauthorized: 401,
    not_found: 404,
    forbidden: 403,
    self_approval: 403,
    needs_direct_approver: 403,
    not_relayed: 403,
    unknown_approver: 403,
    unknown_webhook: 403,
    channel_off: 403,
    bad_signature: 401,
    stale: 401,
    replayed: 409,
    stale_steps: 409,
    already_decided: 409,
    void: 409,
    probe_changed: 409,
    queue_full: 409,
    expired: 410,
    invalid: 400,
    too_large: 413,
    request_timeout: 408,
    steps_hash_required: 422,
    reason_required: 422,
    invalid_grant: 422,
    invalid_patients: 422,
    invalid_remedies: 422,
    invalid_max_level: 422,
    invalid_until: 422,
    until_in_the_past: 422,
    until_too_far: 422,
    invalid_max_heals: 422,
    invalid_proposers: 422,
    remedies_must_be_named: 422,
    not_awaiting_signer: 409,
    same_signer: 409,
    not_active: 409,
    ended: 409,
    busy: 503,
    not_recorded: 500
  }

  defp error(conn, why) do
    {status, text} =
      case why do
        {:not_pending, state} -> {409, "not_pending:#{state}"}
        {:not_awaiting, state} -> {409, "not_awaiting:#{state}"}
        {:policy, p} -> {409, "policy:#{p}"}
        atom when is_atom(atom) -> {Map.get(@statuses, atom, 400), Atom.to_string(atom)}
        _ -> {400, "invalid"}
      end

    json(conn, status, %{error: text})
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
