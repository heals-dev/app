defmodule Healer.Ingest.Router do
  @moduledoc """
  HTTP ingest for tools apps already run:

    * `POST /ingest/alertmanager`: Alertmanager webhook (`Healer.Ingest.Alertmanager`)
    * `POST /v1/logs`, `POST /v1/traces`: OTLP/HTTP, protobuf (`application/x-protobuf`,
      the OTLP default; `Healer.Ingest.OTLPProto`) or JSON (`Healer.Ingest.OTLP`),
      optionally gzip-compressed (`Healer.Ingest.Body`)
    * `GET /healthz`

  Bound to localhost by default; anywhere else it needs TLS and a token
  (`Healer.Ingest.Transport`). When tokens are configured, every ingest
  request needs `Authorization: Bearer <token>`, and the token decides which
  patients and kinds it may report (`Healer.Ingest.Access`); other signals are
  counted as rejected. Bodies are capped at 4 MB.

  JSON responses report what happened: `{"accepted": n, "rejected": n,
  "skipped": n}`. OTLP protobuf requests get the OTLP export response, with
  `partial_success` when something could not be stored.
  """
  use Plug.Router
  use Plug.ErrorHandler

  alias Healer.Ingest.{Access, Alertmanager, Body, OTLP, OTLPProto}

  @otlp_hint "OTLP/HTTP needs Content-Type application/x-protobuf or application/json"
  @parsers Plug.Parsers.init(
             parsers: [:json],
             pass: ["*/*"],
             json_decoder: Jason,
             length: 4_000_000
           )

  plug :match
  plug :authorize
  plug :parse
  plug :dispatch

  get "/healthz" do
    send_resp(conn, 200, "ok")
  end

  post "/ingest/alertmanager" do
    with :ok <- json_only(conn, "Alertmanager webhooks are JSON"),
         do: respond(conn, Alertmanager.to_signals(conn.body_params))
  end

  post "/v1/logs" do
    otlp(conn, :logs)
  end

  post "/v1/traces" do
    otlp(conn, :traces)
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  # Malformed or oversized bodies: answer with the parser's status, no details.
  @impl Plug.ErrorHandler
  def handle_errors(conn, _error), do: send_resp(conn, conn.status, "bad request")

  # OTLP reads its own body (protobuf or JSON, maybe gzip); the rest is JSON.
  @doc false
  def parse(%{path_info: ["v1" | _]} = conn, _opts), do: conn
  def parse(conn, _opts), do: Plug.Parsers.call(conn, @parsers)

  @doc false
  def authorize(%{request_path: "/healthz"} = conn, _opts), do: conn

  def authorize(conn, _opts) do
    case Access.grant(Application.fetch_env!(:healer, :http_ingest), bearer(conn)) do
      {:ok, grant} -> assign(conn, :ingest_grant, grant)
      :error -> conn |> send_resp(401, "unauthorized") |> halt()
    end
  end

  # Only the signals this sender may send; the rest count as rejected.
  defp record(conn, signals) do
    cfg = Application.fetch_env!(:healer, :http_ingest)
    {allowed, refused} = Access.admit(signals, conn.assigns.ingest_grant, cfg)
    {accepted, rejected} = Healer.Ingest.record(allowed)
    {accepted, rejected + refused}
  end

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> token
      _ -> ""
    end
  end

  defp otlp(conn, kind) do
    with {:ok, encoding} <- otlp_encoding(conn),
         {:ok, body, conn} <- Body.read(conn),
         {:ok, export} <- otlp_decode(encoding, kind, body) do
      {signals, skipped} = apply(OTLP, kind, [export])
      {accepted, rejected} = record(conn, signals)

      case encoding do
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
    end
  end

  defp otlp_encoding(conn) do
    case get_req_header(conn, "content-type") do
      ["application/x-protobuf" <> _] -> {:ok, :protobuf}
      ["application/json" <> _] -> {:ok, :json}
      _ -> {:error, 415, @otlp_hint}
    end
  end

  defp otlp_decode(:protobuf, kind, body) do
    case OTLPProto.decode(kind, body) do
      {:ok, export} -> {:ok, export}
      :error -> {:error, 400, "not an OTLP export request"}
    end
  end

  defp otlp_decode(:json, _kind, body) do
    case Jason.decode(body) do
      {:ok, export} when is_map(export) -> {:ok, export}
      _ -> {:error, 400, "invalid JSON"}
    end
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
    {accepted, rejected} = record(conn, signals)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{accepted: accepted, rejected: rejected, skipped: skipped}))
  end
end
