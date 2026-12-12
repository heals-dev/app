defmodule Healer.Ingest.Router do
  @moduledoc """
  HTTP ingest for tools apps already run:

    * `POST /ingest/alertmanager`: Alertmanager webhook (`Healer.Ingest.Alertmanager`).
      A notification is split by each alert's `heals_patient`
      (`Alertmanager.split/2`): from a token for several patients (an
      Alertmanager they share), each patient's alerts count on their own
    * `POST /v1/logs`, `POST /v1/traces`, `POST /v1/metrics`: OTLP/HTTP, protobuf (`application/x-protobuf`,
      the OTLP default; `Healer.Ingest.OTLPProto`) or JSON (`Healer.Ingest.OTLP`),
      optionally gzip-compressed (`Healer.Ingest.Body`). JSON only from a
      token for one patient (or tokenless loopback ingest): `415` otherwise
    * `GET /healthz`

  Bound to localhost by default; anywhere else it needs TLS and a token
  (`Healer.Ingest.Transport`). Behind a trusted proxy (`trusted_proxies`),
  a request counts under its client's address from the forwarding header
  (`Healer.HTTP.Forwarded`). When tokens are configured, every ingest
  request needs `Authorization: Bearer <token>`, and the token decides which
  patients and kinds it may report (`Healer.Ingest.Access`); other signals are
  counted as rejected. Bodies are capped at 4 MB. A refused notification
  or export is logged with its sender, within the sender's log budget.

  A sender (its token, or tokenless loopback ingest) may have at most
  `max_decodes_per_sender` requests (config `:http_ingest`, default 4) being
  read, decoded and recorded at once; one past that gets `429` before its
  body is read. One request is bounded (4 MB, and the element limits of
  `Healer.Ingest.Limits`), so this bounds what one sender holds decoded.

  JSON responses report what happened: `{"accepted": n, "rejected": n,
  "skipped": n}`. OTLP protobuf requests get the OTLP export response, with
  `partial_success` when something could not be stored.
  """
  use Plug.Router
  use Plug.ErrorHandler

  alias Healer.HTTP.{Close, Deadline, Forwarded, Watchdog}
  alias Healer.Ingest.{Access, Alertmanager, Body, Limits, OTLP, OTLPProto, Throttle}

  @malformed "malformed export: a field of the wrong type"
  @otlp_hint "OTLP/HTTP needs Content-Type application/x-protobuf or application/json"
  @json_hint "OTLP JSON is accepted only from a token for one patient: " <>
               "a sender for several patients exports protobuf (http/protobuf)"

  plug Close
  plug Forwarded, :http_ingest
  plug Deadline, :http_ingest
  plug :match
  plug :authorize
  plug :slot
  plug :dispatch

  @slot {__MODULE__, :slot}

  # The decode slot taken in slot/2, and the client's share a request
  # through a trusted proxy holds (`Healer.HTTP.Forwarded`), are given back
  # however the request ends, and the connection's next request has a
  # deadline of its own.
  @impl Plug
  def call(conn, opts) do
    super(conn, opts)
  after
    case Process.delete(@slot) do
      nil -> :ok
      key -> Registry.unregister(Healer.DecodeRegistry, key)
    end

    Forwarded.release()
    Watchdog.rearm()
  end

  get "/healthz" do
    send_resp(conn, 200, "ok")
  end

  # The content type is checked before the body is read, and the body is
  # marked read only once it is all in: a refusal before that closes the
  # connection (Healer.HTTP.Close), so Bandit never drains what is left.
  post "/ingest/alertmanager" do
    with :ok <- json_only(conn, "Alertmanager webhooks are JSON"),
         {:ok, body, conn} <- alertmanager_body(conn),
         conn = Close.read(conn),
         {:ok, split} <- alertmanager_split(conn, body) do
      alertmanager_left_out(conn, split)

      rejected = split.refused + split.malformed + Enum.sum(Map.values(split.left_out))
      respond(conn, {split.signals, split.skipped}, rejected)
    else
      %Plug.Conn{} = conn -> conn
    end
  end

  post "/v1/logs" do
    otlp(conn, :logs)
  end

  post "/v1/traces" do
    otlp(conn, :traces)
  end

  post "/v1/metrics" do
    otlp(conn, :metrics)
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  # Malformed or oversized bodies: answer with the parser's status, no
  # details, and close (the rest of an oversized body is not drained).
  @impl Plug.ErrorHandler
  def handle_errors(conn, _error),
    do: conn |> Close.close() |> send_resp(conn.status, "bad request")

  # The notification's body, within the byte limits (Healer.Ingest.Body).
  # Past one the whole notification is refused, as an OTLP export is.
  defp alertmanager_body(conn) do
    case Body.read(conn, max_inflated: max_inflated()) do
      {:error, status, why, conn} ->
        conn |> alertmanager_refused(status, why) |> send_resp(status, why)

      ok ->
        ok
    end
  end

  # Split by each alert's patient (Alertmanager.split/2): an alert past a
  # bound, of the wrong type, or past its patient's fair share is left out on
  # its own. Only a body that isn't a JSON object with a well-formed alerts
  # array, which no patient's labels can cause, is refused whole.
  defp alertmanager_split(conn, body) do
    case Alertmanager.split(body, conn.assigns.ingest_grant.patients) do
      {:ok, split} -> {:ok, split}
      :error -> conn |> alertmanager_refused(400, @malformed) |> send_resp(400, @malformed)
    end
  end

  # Alerts left out, logged. Past a patient's fair share: for a token that
  # lists its patients (a bounded set), within that patient's own log budget
  # under this sender; for one for any patient, whose names the alerts
  # choose, one line within the sender's. The rest (no patient this sender
  # may name, malformed) within the sender's too.
  defp alertmanager_left_out(conn, split) do
    grant = conn.assigns.ingest_grant
    principal = grant.principal

    left_out_lines(principal, is_list(grant.patients), split.left_out)

    if split.refused > 0 do
      Healer.Triage.warn(principal, fn ->
        "ingest: Alertmanager from #{principal}: #{split.refused} alerts for patients this token may not report for refused"
      end)
    end

    if split.malformed > 0 do
      Healer.Triage.warn(principal, fn ->
        "ingest: Alertmanager from #{principal}: #{split.malformed} alerts malformed or past a limit left out"
      end)
    end
  end

  defp left_out_lines(principal, true, left_out) do
    for {part, n} <- left_out do
      Healer.Triage.warn({principal, part}, fn ->
        "ingest: Alertmanager from #{principal}: #{n} alerts of patient #{Healer.LogText.quoted(part)} past its share of the notification left out"
      end)
    end
  end

  defp left_out_lines(_principal, _listed, left_out) when left_out == %{}, do: :ok

  defp left_out_lines(principal, false, left_out) do
    Healer.Triage.warn(principal, fn ->
      "ingest: Alertmanager from #{principal}: #{Enum.sum(Map.values(left_out))} alerts of " <>
        "#{map_size(left_out)} patients past their share of the notification left out"
    end)
  end

  # Logged within the sender's log budget, like a refused OTLP export.
  defp alertmanager_refused(conn, status, why) do
    principal = conn.assigns.ingest_grant.principal

    Healer.Triage.warn(principal, fn ->
      "ingest: Alertmanager from #{principal}: notification refused (#{status}): #{why}"
    end)

    conn
  end

  @doc false
  # One of the sender's decode slots, before its body is read. Register
  # first, then count, and take it back if over: concurrent requests can't
  # all see room.
  def slot(%{assigns: %{ingest_grant: grant}} = conn, _opts) do
    key = {:ingest, grant.principal}
    {:ok, _} = Registry.register(Healer.DecodeRegistry, key, 1)
    Process.put(@slot, key)
    max = Application.fetch_env!(:healer, :http_ingest)[:max_decodes_per_sender] || 4

    if length(Registry.lookup(Healer.DecodeRegistry, key)) > max do
      Registry.unregister(Healer.DecodeRegistry, key)
      Process.delete(@slot)

      conn
      |> put_resp_header("retry-after", "1")
      |> send_resp(429, "too many requests at once")
      |> halt()
    else
      conn
    end
  end

  def slot(conn, _opts), do: conn

  @doc false
  def authorize(%{request_path: "/healthz"} = conn, _opts), do: conn

  def authorize(conn, _opts) do
    cfg = Application.fetch_env!(:healer, :http_ingest)
    peer = conn.remote_ip

    if not Access.tokens?(cfg) and not loopback_host?(conn.host) do
      # Tokenless ingest is for this machine only: a request naming another
      # host (DNS rebinding from a browser) is refused.
      conn |> send_resp(403, "forbidden") |> halt()
    else
      # The token is always checked (in constant time), even for an address
      # that has used up its failed attempts: a valid token gets through, so
      # someone guessing from a shared address can't lock its real senders
      # out. Tokens are at least 32 bytes, so guessing is hopeless anyway; the
      # throttle only caps the work and the noise of a guesser.
      case Access.grant(cfg, bearer(conn)) do
        {:ok, grant} -> admit(conn, grant)
        :error -> refuse(conn, peer)
      end
    end
  end

  # Within the sender's request rate, or 429.
  defp admit(conn, grant) do
    got =
      Throttle.take(
        {:requests, grant.principal},
        1,
        rate(:requests_per_second),
        rate(:request_burst)
      )

    if got == 1 do
      assign(conn, :ingest_grant, grant)
    else
      conn |> put_resp_header("retry-after", "1") |> send_resp(429, "too many requests") |> halt()
    end
  end

  # A wrong token: 401, counted; 429 once the address has used up its failures.
  defp refuse(conn, peer) do
    if Throttle.blocked?(peer) do
      conn |> send_resp(429, "too many failed attempts") |> halt()
    else
      Throttle.failed(peer)
      conn |> send_resp(401, "unauthorized") |> halt()
    end
  end

  @doc false
  @spec loopback_host?(String.t()) :: boolean()
  def loopback_host?(host) when host in ["localhost", "::1", "[::1]"], do: true

  def loopback_host?(host) when is_binary(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      _ -> false
    end
  end

  def loopback_host?(_), do: false

  # Only the signals this sender may send, within its rate; the rest count as
  # rejected. Returns {accepted, rejected, limited}: limited is how many of the
  # rejected were over the sender's signal rate.
  #
  # A sender that may report for several patients (a collector or an
  # Alertmanager several patients' apps share) has a bucket per patient
  # below its own (`patient_signals_per_second`, `patient_signal_burst`),
  # and what the shared bucket holds goes to the patients in turn: one
  # patient's flood can't take the whole of it from the others.
  #
  # A signal whose patient isn't a name Triage would store (`Triage.key?/1`:
  # at most 255 bytes of UTF-8) is rejected first, before its patient names
  # a bucket.
  defp record(conn, signals) do
    cfg = Application.fetch_env!(:healer, :http_ingest)
    grant = conn.assigns.ingest_grant
    principal = grant.principal
    {named, unnamed} = Enum.split_with(signals, &Healer.Triage.key?(to_string(&1.patient)))
    {allowed, refused} = Access.admit(named, grant, cfg)
    {shares, over_patient} = patient_shares(allowed, grant)

    got =
      if shares == [],
        do: 0,
        else:
          Throttle.take(
            {:signals, principal},
            length(shares),
            rate(:signals_per_second),
            rate(:signal_burst)
          )

    {within, over} = Enum.split(shares, got)
    {accepted, rejected} = Healer.Ingest.record(within, principal)
    limited = length(over) + over_patient
    {accepted, rejected + refused + length(unnamed) + limited, limited}
  end

  defp patient_shares(allowed, %{patients: patients})
       when is_list(patients) and length(patients) < 2,
       do: {allowed, 0}

  defp patient_shares(allowed, grant) do
    shares =
      allowed
      |> Enum.group_by(& &1.patient)
      |> Map.new(fn {patient, list} ->
        got =
          Throttle.take(
            {:signals, grant.principal, patient},
            length(list),
            rate(:patient_signals_per_second),
            rate(:patient_signal_burst)
          )

        {patient, got}
      end)

    {kept, _} =
      Enum.flat_map_reduce(allowed, shares, fn s, left ->
        case Map.fetch!(left, s.patient) do
          0 -> {[], left}
          n -> {[s], %{left | s.patient => n - 1}}
        end
      end)

    # In turns, so what the shared bucket can't hold is spread too.
    kept = Access.turns(kept)
    {kept, length(allowed) - length(kept)}
  end

  @rate_defaults [
    requests_per_second: 50,
    request_burst: 200,
    signals_per_second: 200,
    signal_burst: 2_000,
    patient_signals_per_second: 50,
    patient_signal_burst: 500
  ]

  defp rate(key) do
    rates = Application.fetch_env!(:healer, :http_ingest)[:rate_limit] || []
    Keyword.get(rates, key, @rate_defaults[key])
  end

  # Every signal over the sender's rate: 429, so the sender retries later. When
  # only some were, the request was partly accepted: 200, with them counted as
  # rejected (OTLP's partial_success), so nothing accepted is sent twice.
  defp limited?(accepted, rejected, limited), do: limited > 0 and limited == accepted + rejected

  defp too_many(conn, rejected) do
    conn
    |> put_resp_header("retry-after", "1")
    |> put_resp_content_type("application/json")
    |> send_resp(429, Jason.encode!(%{accepted: 0, rejected: rejected, error: "rate limited"}))
  end

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> token
      _ -> ""
    end
  end

  defp otlp(conn, kind) do
    with {:ok, encoding} <- otlp_encoding(conn),
         :ok <- json_sender(conn, kind, encoding),
         {:ok, body, conn} <- read(conn, kind),
         conn = Close.read(conn),
         {:ok, export, left_out} <- otlp_decode(conn, encoding, kind, body),
         {:ok, {signals, skipped}} <- convert(fn -> apply(OTLP, kind, [export]) end) do
      {accepted, rejected, limited} = record(conn, signals)
      rejected = rejected + left_out

      case encoding do
        _ when limited > 0 and accepted == 0 and rejected == limited ->
          too_many(conn, rejected)

        :protobuf ->
          conn
          |> put_resp_content_type("application/x-protobuf", nil)
          |> send_resp(200, OTLPProto.response(kind, rejected))

        :json ->
          json(conn, %{accepted: accepted, rejected: rejected, skipped: skipped})
      end
    else
      {:error, status, message, conn} -> send_resp(conn, status, message)
      {:error, status, message} -> send_resp(conn, status, message)
      :malformed -> send_resp(conn, 400, @malformed)
    end
  end

  # A well-formed JSON body can still hold a field of the wrong type (a
  # string where a record goes, a map where a scalar does) that makes the
  # conversion raise. That is the sender's error: 400, not a 500 whose
  # trace Bandit logs, outside the sender's log budget, with its values.
  defp convert(fun) do
    {:ok, fun.()}
  rescue
    _ -> :malformed
  end

  defp otlp_encoding(conn) do
    case get_req_header(conn, "content-type") do
      ["application/x-protobuf" <> _] -> {:ok, :protobuf}
      ["application/json" <> _] -> {:ok, :json}
      _ -> {:error, 415, @otlp_hint}
    end
  end

  # OTLP JSON is checked and decoded whole, so one app's record past a
  # bound (or of the wrong type) would refuse a shared collector's whole
  # export: only a sender for one patient may send it. A shared sender
  # exports protobuf, where such a record is left out on its own.
  defp json_sender(conn, kind, :json) do
    if Access.otlp_json?(conn.assigns.ingest_grant),
      do: :ok,
      else: refused(conn, kind, 415, @json_hint)
  end

  defp json_sender(_conn, _kind, :protobuf), do: :ok

  # The body, within the byte limits: past one the whole export is refused,
  # logged within the sender's log budget like any refused export.
  defp read(conn, kind) do
    case Body.read(conn, max_inflated: max_inflated()) do
      {:error, status, why, conn} -> refused(conn, kind, status, why)
      ok -> ok
    end
  end

  defp max_inflated,
    do: Application.fetch_env!(:healer, :http_ingest)[:max_inflated_bytes] || 4_000_000

  # Counted on the wire before anything is built (Healer.Ingest.Limits). A
  # protobuf record past a limit is left out and counted as rejected; the
  # rest is decoded. The totals are shared by patient, the names this
  # sender may not use counting as one. A refused export is logged within the sender's log
  # budget, so whoever runs a shared collector can see whose it was.
  defp otlp_decode(conn, :protobuf, kind, body) do
    patients = conn.assigns.ingest_grant.patients

    with {:ok, body, left_out} <- Limits.check_otlp(kind, body, patients: patients),
         {:ok, export} <- OTLPProto.decode(kind, body) do
      if left_out > 0, do: warn(conn, kind, "#{left_out} records past a limit left out")
      {:ok, export, left_out}
    else
      {:error, why} -> refused(conn, kind, 413, why)
      :error -> refused(conn, kind, 400, "not an OTLP export request")
    end
  end

  defp otlp_decode(conn, :json, kind, body) do
    case Limits.decode_json(body) do
      {:ok, export} when is_map(export) -> {:ok, export, 0}
      {:error, "invalid JSON"} -> refused(conn, kind, 400, "invalid JSON")
      {:error, why} -> refused(conn, kind, 413, why)
      _ -> refused(conn, kind, 400, "invalid JSON")
    end
  end

  defp refused(conn, kind, status, why) do
    warn(conn, kind, "export refused (#{status}): #{why}")
    {:error, status, why, conn}
  end

  defp warn(conn, kind, text) do
    principal = conn.assigns.ingest_grant.principal
    Healer.Triage.warn(principal, fn -> "ingest: OTLP #{kind} from #{principal}: #{text}" end)
  end

  defp json(conn, map) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(map))
  end

  defp json_only(conn, hint) do
    case get_req_header(conn, "content-type") do
      ["application/json" <> _] ->
        :ok

      _ ->
        send_resp(conn, 415, hint)
    end
  end

  defp respond(conn, {signals, skipped}, left_out) do
    {accepted, rejected, limited} = record(conn, signals)
    rejected = rejected + left_out

    if limited?(accepted, rejected, limited) do
      too_many(conn, rejected)
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{accepted: accepted, rejected: rejected, skipped: skipped})
      )
    end
  end
end
