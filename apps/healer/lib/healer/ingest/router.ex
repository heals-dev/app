defmodule Healer.Ingest.Router do
  @moduledoc """
  HTTP ingest for tools apps already run:

    * `POST /ingest/alertmanager`: Alertmanager webhook (`Healer.Ingest.Alertmanager`).
      From a token for several patients, a notification holds one patient's
      alerts (the route groups by `heals_patient`): `400` otherwise
    * `POST /v1/logs`, `POST /v1/traces`, `POST /v1/metrics`: OTLP/HTTP, protobuf (`application/x-protobuf`,
      the OTLP default; `Healer.Ingest.OTLPProto`) or JSON (`Healer.Ingest.OTLP`),
      optionally gzip-compressed (`Healer.Ingest.Body`). JSON only from a
      token for one patient (or tokenless loopback ingest): `415` otherwise
    * `GET /healthz`

  Bound to localhost by default; anywhere else it needs TLS and a token
  (`Healer.Ingest.Transport`). When tokens are configured, every ingest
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

  alias Healer.HTTP.{Close, Deadline, Watchdog}
  alias Healer.Ingest.{Access, Alertmanager, Body, Limits, OTLP, OTLPProto, Throttle}

  @malformed "malformed export: a field of the wrong type"
  @otlp_hint "OTLP/HTTP needs Content-Type application/x-protobuf or application/json"
  @json_hint "OTLP JSON is accepted only from a token for one patient: " <>
               "a sender for several patients exports protobuf (http/protobuf)"
  @group_hint "an Alertmanager notification from a token for several patients holds " <>
                "one patient's alerts: group the route by heals_patient"
  @parsers Plug.Parsers.init(
             parsers: [:json],
             pass: ["*/*"],
             json_decoder: {Healer.Ingest.Limits, :decode!, []},
             length: 4_000_000
           )

  plug Close
  plug Deadline, :http_ingest
  plug :match
  plug :authorize
  plug :slot
  plug :parse
  plug :dispatch

  @slot {__MODULE__, :slot}

  # The decode slot taken in slot/2 is given back however the request ends,
  # and the connection's next request has a deadline of its own.
  @impl Plug
  def call(conn, opts) do
    super(conn, opts)
  after
    case Process.delete(@slot) do
      nil -> :ok
      key -> Registry.unregister(Healer.DecodeRegistry, key)
    end

    Watchdog.rearm()
  end

  get "/healthz" do
    send_resp(conn, 200, "ok")
  end

  post "/ingest/alertmanager" do
    with :ok <- json_only(conn, "Alertmanager webhooks are JSON"),
         :ok <- one_patient(conn),
         {:ok, converted} <- convert(fn -> Alertmanager.to_signals(conn.body_params) end) do
      respond(conn, converted)
    else
      :malformed -> conn |> alertmanager_refused(400, @malformed) |> send_resp(400, @malformed)
      conn -> conn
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

  # An Alertmanager notification is parsed and checked whole, so for a
  # token for several patients (an Alertmanager they share) it holds one
  # patient's alerts: the route groups by heals_patient. One patient's alerts
  # past a bound (or of the wrong type) then refuse its own notification,
  # not the others' alerts with it. Like OTLP JSON (json_sender/3).
  defp one_patient(conn) do
    patients =
      case conn.body_params do
        %{"alerts" => alerts} when is_list(alerts) ->
          alerts |> Enum.map(&alert_patient/1) |> Enum.uniq() |> length()

        _ ->
          0
      end

    if patients < 2 or Access.otlp_json?(conn.assigns.ingest_grant) do
      :ok
    else
      conn |> alertmanager_refused(400, @group_hint) |> send_resp(400, @group_hint)
    end
  end

  defp alert_patient(%{"labels" => %{"heals_patient" => patient}}), do: patient
  defp alert_patient(_alert), do: nil

  defp parse_error(%Plug.Parsers.RequestTooLargeError{}), do: "body over 4000000 bytes"
  defp parse_error(%Plug.Parsers.ParseError{exception: %{message: why}}), do: why
  defp parse_error(_error), do: "malformed body"

  # Logged within the sender's log budget, like a refused OTLP export.
  defp alertmanager_refused(conn, status, why) do
    principal = conn.assigns.ingest_grant.principal

    Healer.Triage.warn(principal, fn ->
      "ingest: Alertmanager from #{principal}: notification refused (#{status}): #{why}"
    end)

    conn
  end

  # Only the Alertmanager route has a JSON body to parse; OTLP reads its own
  # (protobuf or JSON, maybe gzip). Nothing else is read: /healthz skips the
  # token check and the rate limit, so its body must never be read or decoded.
  @doc false
  # A notification refused here is logged with its sender, then answered
  # by handle_errors/2.
  def parse(%{method: "POST", path_info: ["ingest", "alertmanager"]} = conn, _opts) do
    conn |> Plug.Parsers.call(@parsers) |> Close.read()
  rescue
    e ->
      alertmanager_refused(conn, Plug.Exception.status(e), parse_error(e))
      reraise e, __STACKTRACE__
  end

  def parse(conn, _opts), do: conn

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

  defp respond(conn, {signals, skipped}) do
    {accepted, rejected, limited} = record(conn, signals)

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
