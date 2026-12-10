defmodule Healer.Ingest.Router do
  @moduledoc """
  HTTP ingest for tools apps already run:

    * `POST /ingest/alertmanager`: Alertmanager webhook (`Healer.Ingest.Alertmanager`)
    * `POST /v1/logs`, `POST /v1/traces`: OTLP/HTTP with JSON encoding (`Healer.Ingest.OTLP`)
    * `GET /healthz`

  Bound to localhost by default; anywhere else it needs TLS
  (`Healer.Ingest.Transport`). When a token is configured
  (`HEALS_INGEST_TOKEN`), every ingest request needs
  `Authorization: Bearer <token>`. Bodies are capped at 4 MB.

  Responses report what happened: `{"accepted": n, "rejected": n, "skipped": n}`.
  """
  use Plug.Router
  use Plug.ErrorHandler

  alias Healer.Ingest.{Alertmanager, OTLP}

  @otlp_hint "send OTLP as JSON: set OTEL_EXPORTER_OTLP_PROTOCOL=http/json"

  plug :match
  plug :authorize

  plug Plug.Parsers,
    parsers: [:json],
    pass: ["*/*"],
    json_decoder: Jason,
    length: 4_000_000

  plug :dispatch

  get "/healthz" do
    send_resp(conn, 200, "ok")
  end

  post "/ingest/alertmanager" do
    with :ok <- json_only(conn, "Alertmanager webhooks are JSON"),
         do: respond(conn, Alertmanager.to_signals(conn.body_params))
  end

  post "/v1/logs" do
    with :ok <- json_only(conn, @otlp_hint), do: respond(conn, OTLP.logs(conn.body_params))
  end

  post "/v1/traces" do
    with :ok <- json_only(conn, @otlp_hint), do: respond(conn, OTLP.traces(conn.body_params))
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  # Malformed or oversized bodies: answer with the parser's status, no details.
  @impl Plug.ErrorHandler
  def handle_errors(conn, _error), do: send_resp(conn, conn.status, "bad request")

  @doc false
  def authorize(%{request_path: "/healthz"} = conn, _opts), do: conn

  def authorize(conn, _opts) do
    case Application.fetch_env!(:healer, :http_ingest)[:token] do
      nil ->
        conn

      token ->
        if Plug.Crypto.secure_compare(bearer(conn), token) do
          conn
        else
          conn |> send_resp(401, "unauthorized") |> halt()
        end
    end
  end

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> token
      _ -> ""
    end
  end

  # OTLP's default encoding is protobuf; Phase 1 reads JSON only.
  defp json_only(conn, hint) do
    case get_req_header(conn, "content-type") do
      ["application/json" <> _] ->
        :ok

      _ ->
        send_resp(conn, 415, hint)
    end
  end

  defp respond(conn, {signals, skipped}) do
    {accepted, rejected} = Healer.Ingest.record(signals)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{accepted: accepted, rejected: rejected, skipped: skipped}))
  end
end
