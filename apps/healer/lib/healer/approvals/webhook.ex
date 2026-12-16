defmodule Healer.Approvals.Webhook do
  @moduledoc """
  The webhook channel: each new request, and each change to it, is POSTed to
  the configured URLs, signed; a named approver's answer can come back
  through a signed callback.

      config :healer, :approvals,
        webhooks: [
          %{id: "oncall", url: "https://oncall.internal/heals",
            secret: "<32+ bytes>", callback_secret: "<32+ bytes>",
            patients: ["checkout/*"], ca_file: "/etc/heals/oncall-ca.pem"}
        ]

  or the same as a JSON list in a file (`webhooks_file:`,
  `HEALS_APPROVAL_WEBHOOKS_FILE`; keep it mode 0600).

  ## Deliveries

  `POST <url>` with a JSON body (`type` is `dev.heals.approval.requested` or
  `dev.heals.approval.updated`; `request` is what every channel shows, never
  secrets) and headers:

      heals-delivery:  <uuid, the same on every retry>
      heals-timestamp: <unix seconds of this attempt>
      heals-signature: v1=<hex HMAC-SHA-384(secret, "<timestamp>.<delivery>.<body>")>

  A receiver recomputes the HMAC over the exact body bytes, compares in
  constant time, refuses a timestamp more than 5 minutes off, and drops a
  delivery id it has seen. Any 2xx is success; anything else is retried with
  exponential backoff (`Healer.Approvals.Webhook.Sender`). `https` URLs are
  verified (TLS 1.3, `ca_file` or the system's CAs); `http` only to a
  loopback address.

  ## Chat

  A webhook with `format: "chat"` posts a message people read instead:
  `{"text": "..."}` to an incoming-webhook URL (Slack, Mattermost,
  Rocket.Chat and others take that body). No `secret` or
  `callback_secret`: the URL is the secret (keep it in `webhooks_file`, mode
  0600), and answers come through the approvals API (`heals approve`,
  `heals deny`), never through chat.

      %{id: "oncall-chat", format: "chat", url: "https://hooks.slack.com/services/...",
        patients: ["*"]}

  It posts when a request is made (what, why, the steps, how many
  approvals, until when, and the commands to answer), and once more when
  the request is answered or ends (approved, queued, denied, expired,
  void); not for each approval in between. Text that came from detectors or
  probes (incident source, subject, step parameters) is quoted as code,
  with `&`, `<` and `>` escaped and backticks replaced, so it can't mention
  people, link anywhere or break out of the quote.

  ## Freezes

  Every webhook whose `patients` cover the patient also hears when a
  security incident freezes a patient and when a person lifts the freeze
  (`notice/2`): a chat webhook as a message, any other as a signed delivery
  of type `dev.heals.patient.frozen` or `dev.heals.patient.lifted` with
  `patient`, `incident` (`id`, `kind`, `source`, `subject`) or `by` and
  `reason`. Grants (`Healer.Grants`) send `dev.heals.grant.granted`,
  `.heal` (a treatment it covered finished: `patient`, `outcome`),
  `.narrowed` (a patient taken out: `patient`, `reason`) and `.ended`, each
  with the `grant`; together they are the live digest of what heals did
  under it. Receivers should ignore types they don't know.

  ## Callbacks

  `POST /v1/webhooks/<id>/callback` on the approvals API, JSON:

      {"request_id": "...", "steps_hash": "...", "decision": "approve" | "deny",
       "approver": "alice", "timestamp": 1765500000, "nonce": "<16-64 [A-Za-z0-9_-]>",
       "reason": "..."}

  with `heals-signature: v1=<hex HMAC-SHA-384(callback_secret, S)>` where S
  is these lines joined by `\\n`: `heals-callback-v1`, the webhook id,
  request_id, steps_hash, decision, approver, timestamp, nonce, reason
  (empty if none; last, so it may hold newlines).

  The answer counts only if the webhook channel is on (in `channels`), the
  signature holds, the timestamp is within
  5 minutes, the nonce was never used by this webhook, the approver exists,
  allows this webhook to relay for them (`relays`), holds the role for the
  patient, and the patient is in the webhook's `patients`. A webhook can't
  invent approvers or answer on its own: it relays a named person's
  decision, and a request that needs two approvals needs one from someone
  signed in to the healer itself.
  """
  @behaviour Healer.Approvals.Channel

  import Ecto.Query

  alias Healer.Approvals.{Approvers, Channel, Nonce}
  alias Healer.Ingest.Router
  alias Healer.Repo

  require Logger

  @key {__MODULE__, :webhooks}
  @min_secret 32
  @skew_s 300
  @max_nonces 10_000
  @id_re ~r/\A[a-z0-9-]{1,32}\z/
  @nonce_re ~r/\A[A-Za-z0-9_-]{16,64}\z/
  @hash_re ~r/\A[0-9a-f]{96}\z/

  @impl true
  def describe,
    do: %{
      name: "webhook",
      delivers: true,
      answers: true,
      proof: "HMAC-SHA-384 callback signature, relaying a named approver"
    }

  # --- Config ---------------------------------------------------------------

  @doc """
  Reads and checks the configured webhooks (inline and from
  `webhooks_file`); called at startup. `{:error, why}` stops the healer.
  """
  @spec load() :: :ok | {:error, String.t()}
  def load do
    cfg = Application.get_env(:healer, :approvals, [])

    with {:ok, from_file} <- read_file(cfg[:webhooks_file]),
         {:ok, hooks} <- validate((cfg[:webhooks] || []) ++ from_file) do
      :persistent_term.put(@key, hooks)
      :ok
    end
  end

  @doc "The loaded webhooks."
  @spec webhooks() :: [map()]
  def webhooks, do: :persistent_term.get(@key, [])

  @doc "A loaded webhook by id, or nil."
  @spec webhook(String.t()) :: map() | nil
  def webhook(id), do: Enum.find(webhooks(), &(&1.id == id))

  defp read_file(nil), do: {:ok, []}

  defp read_file(path) do
    with {:ok, text} <- File.read(path),
         {:ok, list} when is_list(list) <- Jason.decode(text) do
      {:ok, Enum.map(list, &atomize/1)}
    else
      _ -> {:error, "approval webhooks file #{path}: not readable as a JSON list"}
    end
  end

  @fields ~w(id url secret callback_secret patients ca_file format)
  defp atomize(%{} = m),
    do: for({k, v} <- m, k in @fields, into: %{}, do: {String.to_existing_atom(k), v})

  defp atomize(_other), do: %{}

  @doc false
  @spec validate([map()]) :: {:ok, [map()]} | {:error, String.t()}
  def validate(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn h, {:ok, acc} ->
      case check(h) do
        {:ok, h} -> {:cont, {:ok, [h | acc]}}
        {:error, why} -> {:halt, {:error, "approval webhook #{inspect(h[:id])}: #{why}"}}
      end
    end)
    |> case do
      {:ok, hooks} ->
        ids = Enum.map(hooks, & &1.id)

        if length(Enum.uniq(ids)) == length(ids),
          do: {:ok, Enum.reverse(hooks)},
          else: {:error, "approval webhook ids must be unique"}

      error ->
        error
    end
  end

  defp check(%{format: "chat", id: id, url: url} = h) do
    h = Map.merge(%{patients: ["*"], ca_file: nil}, h)

    with :ok <- valid(is_binary(id) and Regex.match?(@id_re, id), "id must be [a-z0-9-]{1,32}"),
         :ok <-
           valid(
             h[:secret] == nil and h[:callback_secret] == nil,
             "a chat webhook takes no secret or callback_secret (the URL is the secret)"
           ),
         :ok <- valid(url?(url), "url must be https, or http to a loopback address"),
         :ok <- valid(globs?(h.patients), "patients must be a list of patient globs"),
         :ok <- valid(h.ca_file == nil or File.regular?(h.ca_file), "ca_file not found") do
      {:ok, Map.merge(h, %{secret: nil, callback_secret: nil})}
    end
  end

  defp check(%{format: f}) when f not in ["heals", "chat"],
    do: {:error, ~s(format must be "heals" or "chat")}

  defp check(%{id: id, url: url, secret: secret} = h) do
    h = Map.merge(%{patients: ["*"], callback_secret: nil, ca_file: nil, format: "heals"}, h)

    with :ok <- valid(is_binary(id) and Regex.match?(@id_re, id), "id must be [a-z0-9-]{1,32}"),
         :ok <- secrets(secret, h.callback_secret),
         :ok <- valid(url?(url), "url must be https, or http to a loopback address"),
         :ok <- valid(globs?(h.patients), "patients must be a list of patient globs"),
         :ok <- valid(h.ca_file == nil or File.regular?(h.ca_file), "ca_file not found") do
      {:ok, h}
    end
  end

  defp check(_h), do: {:error, "needs id, url and secret (or format: \"chat\")"}

  defp valid(true, _why), do: :ok
  defp valid(false, why), do: {:error, why}

  defp secrets(secret, callback) do
    cond do
      not secret?(secret) -> {:error, "secret must be at least #{@min_secret} bytes"}
      callback == nil -> :ok
      not secret?(callback) -> {:error, "callback_secret too short"}
      callback == secret -> {:error, "callback_secret must differ"}
      true -> :ok
    end
  end

  defp secret?(s), do: is_binary(s) and byte_size(s) >= @min_secret

  defp globs?(list) when is_list(list) and list != [],
    do: Enum.all?(list, &(is_binary(&1) and &1 != "" and byte_size(&1) <= 128))

  defp globs?(_), do: false

  defp url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} when is_binary(h) and h != "" -> true
      %URI{scheme: "http", host: h} when is_binary(h) -> Router.loopback_host?(h)
      _ -> false
    end
  end

  defp url?(_), do: false

  # --- Deliveries -----------------------------------------------------------

  @impl true
  def deliver(event, %{"patient" => patient} = request) do
    for h <- webhooks(),
        Enum.any?(h.patients, &Approvers.scope_matches?(&1, patient)),
        tells?(h, event, request) do
      __MODULE__.Sender.enqueue(h, payload(h, event, request), %{
        patient: patient,
        principal: principal(request["id"]),
        executor: request["executor"],
        origin: get_in(request, ["proposer", "origin"]),
        request: request["id"]
      })
    end

    :ok
  end

  # The sender the request is charged to (Healer.Approvals), for its share
  # of a webhook's queue.
  defp principal(id) when is_binary(id),
    do: Repo.one(from r in Healer.Approvals.Request, where: r.id == ^id, select: r.principal)

  defp principal(_id), do: nil

  # A chat webhook hears a request once when made and once when it ends;
  # the others hear every change.
  defp tells?(%{format: "chat"}, :updated, %{"state" => "pending"}), do: false
  defp tells?(_h, _event, _request), do: true

  @doc """
  Announces a freeze (`:frozen`, with `patient`, `incident` and `at`) or a
  lift (`:lifted`, with `patient`, `by` and `reason`) to every webhook
  whose `patients` cover the patient, while the webhook channel is on.
  Never blocks.
  """
  @spec notice(:frozen | :lifted, map()) :: :ok
  def notice(:grant, %{grant: g} = info) do
    if Channel.on?(__MODULE__) do
      patients = if info[:patient], do: [info.patient], else: g.patients

      for h <- webhooks(), for_any?(h, patients) do
        __MODULE__.Sender.enqueue(h, notice_payload(h, :grant, info), %{patient: hd(patients)})
      end
    end

    :ok
  rescue
    e ->
      Logger.warning("approvals: grant notice not sent: #{Exception.message(e)}")
      :ok
  end

  def notice(event, %{patient: patient} = info) do
    if Channel.on?(__MODULE__) do
      for h <- webhooks(), Enum.any?(h.patients, &Approvers.scope_matches?(&1, patient)) do
        __MODULE__.Sender.enqueue(h, notice_payload(h, event, info), %{patient: patient})
      end
    end

    :ok
  rescue
    e ->
      Logger.warning("approvals: freeze notice not sent: #{Exception.message(e)}")
      :ok
  end

  # A hook for any of a grant's patients or globs (a glob matches itself).
  defp for_any?(h, patients),
    do: Enum.any?(h.patients, fn scope -> Enum.any?(patients, &scope_covers?(scope, &1)) end)

  defp scope_covers?(scope, patient),
    do: scope == patient or Approvers.scope_matches?(scope, patient)

  defp notice_payload(%{format: "chat"}, event, info),
    do: %{"text" => __MODULE__.Chat.notice(event, info)}

  defp notice_payload(h, :frozen, %{incident: i} = info) do
    %{
      "type" => "dev.heals.patient.frozen",
      "webhook" => h.id,
      "time" => info[:at] || DateTime.utc_now(),
      "patient" => info.patient,
      "incident" => %{
        "id" => i.id,
        "kind" => i.kind,
        "source" => i.source,
        "subject" => i.subject
      }
    }
  end

  defp notice_payload(h, :grant, %{what: what, grant: g} = info) do
    %{
      "type" => "dev.heals.grant.#{what}",
      "webhook" => h.id,
      "time" => DateTime.utc_now(),
      "grant" => g,
      "patient" => info[:patient],
      "outcome" => info[:outcome],
      "reason" => info[:reason]
    }
  end

  defp notice_payload(h, :lifted, info) do
    %{
      "type" => "dev.heals.patient.lifted",
      "webhook" => h.id,
      "time" => DateTime.utc_now(),
      "patient" => info.patient,
      "by" => info.by,
      "reason" => info[:reason]
    }
  end

  defp payload(%{format: "chat"}, event, request),
    do: %{"text" => __MODULE__.Chat.request(event, request)}

  defp payload(h, event, request) do
    %{
      "type" => "dev.heals.approval.#{event}",
      "webhook" => h.id,
      "time" => DateTime.utc_now(),
      "request" => request,
      "callback" => if(h.callback_secret, do: "/v1/webhooks/#{h.id}/callback")
    }
  end

  @doc """
  The signature of one delivery attempt: hex HMAC-SHA-384 over
  `"<timestamp>.<delivery>.<body>"`.
  """
  @spec sign(binary(), integer(), String.t(), binary()) :: String.t()
  def sign(secret, timestamp, delivery, body),
    do:
      :crypto.mac(:hmac, :sha384, secret, "#{timestamp}.#{delivery}.#{body}")
      |> Base.encode16(case: :lower)

  # --- Callbacks ------------------------------------------------------------

  @doc "The string a callback signs (see the moduledoc)."
  @spec callback_string(String.t(), map()) :: String.t()
  def callback_string(webhook_id, p) do
    Enum.join(
      [
        "heals-callback-v1",
        webhook_id,
        p["request_id"],
        p["steps_hash"],
        p["decision"],
        p["approver"],
        to_string(p["timestamp"]),
        p["nonce"],
        p["reason"] || ""
      ],
      "\n"
    )
  end

  @impl true
  @doc """
  Verifies a callback: `%{webhook: id, signature: header, params: body}`.
  `{:ok, answer}` or `{:error, why}`; the nonce is spent only once
  the signature holds.
  """
  def verify(%{webhook: id, signature: signature, params: %{} = p}) do
    with %{callback_secret: secret} = h when is_binary(secret) <-
           answering(id) || {:error, :unknown_webhook},
         :ok <- fields(p),
         :ok <- signed(secret, id, p, signature),
         :ok <- fresh(p["timestamp"]),
         :ok <- spend(id, p["nonce"]),
         {:ok, approver} <- relayed_by(p["approver"], id, p["timestamp"]) do
      {:ok,
       %{
         request_id: p["request_id"],
         decision: String.to_existing_atom(p["decision"]),
         approver: approver,
         steps_hash: p["steps_hash"],
         reason: p["reason"],
         channel: "webhook:#{id}",
         relayed: true,
         auth: %{method: "webhook_signature", issued_at: p["timestamp"]},
         scopes: h.patients
       }}
    else
      %{} -> {:error, :unknown_webhook}
      {:error, _} = error -> error
    end
  end

  def verify(_input), do: {:error, :invalid}

  @doc """
  A loaded webhook that may answer now, or nil: none while the webhook
  channel is off (not in `channels`), whatever webhooks are configured.
  """
  @spec answering(String.t()) :: map() | nil
  def answering(id), do: if(Channel.on?(__MODULE__), do: webhook(id))

  defp fields(p) do
    checks = [
      match?({:ok, _}, Ecto.UUID.cast(p["request_id"])),
      text?(p["steps_hash"], @hash_re),
      p["decision"] in ["approve", "deny"],
      Approvers.valid_id?(p["approver"]),
      is_integer(p["timestamp"]),
      text?(p["nonce"], @nonce_re),
      is_nil(p["reason"]) or (is_binary(p["reason"]) and byte_size(p["reason"]) <= 2_000)
    ]

    if Enum.all?(checks), do: :ok, else: {:error, :invalid}
  end

  defp text?(s, re), do: is_binary(s) and Regex.match?(re, s)

  defp signed(secret, id, p, "v1=" <> hex) do
    expected = :crypto.mac(:hmac, :sha384, secret, callback_string(id, p))

    case Base.decode16(hex, case: :mixed) do
      {:ok, got} ->
        if Plug.Crypto.secure_compare(got, expected), do: :ok, else: {:error, :bad_signature}

      :error ->
        {:error, :bad_signature}
    end
  end

  defp signed(_secret, _id, _p, _sig), do: {:error, :bad_signature}

  defp fresh(ts) do
    if abs(System.os_time(:second) - ts) <= skew(), do: :ok, else: {:error, :stale}
  end

  @doc "How far a callback's signed timestamp may be from now (`callback_skew_s`), in seconds."
  @spec skew() :: pos_integer()
  def skew, do: Application.get_env(:healer, :approvals, [])[:callback_skew_s] || @skew_s

  # Each nonce once per webhook, kept until no answer with it could be
  # fresh. The table is bounded: past it, answers wait (nothing is cleared).
  defp spend(id, nonce) do
    count = Repo.aggregate(from(n in Nonce, where: n.webhook == ^id), :count)

    if count >= @max_nonces do
      {:error, :busy}
    else
      expires = DateTime.add(DateTime.utc_now(), 2 * skew(), :second)

      case Repo.insert_all(Nonce, [%{webhook: id, nonce: nonce, expires_at: expires}],
             on_conflict: :nothing
           ) do
        {1, _} -> :ok
        {0, _} -> {:error, :replayed}
      end
    end
  end

  # Revoked approvers too: a relay is sign-in without a credential row. And
  # the callback must be signed after the approver's last revocation
  # (`not_before`) by more than the skew allowed (`Approvers.relayed_after?/2`):
  # one signed before it, delivered late, doesn't count once the approver
  # is restored.
  defp relayed_by(approver_id, webhook_id, signed_at) do
    case Approvers.unrevoked(approver_id) do
      nil ->
        {:error, :unknown_approver}

      a ->
        cond do
          webhook_id not in a.relays -> {:error, :not_relayed}
          not Approvers.relayed_after?(a.not_before, signed_at) -> {:error, :unknown_approver}
          true -> {:ok, a}
        end
    end
  end
end
