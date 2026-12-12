defmodule Healer.HTTP.Close do
  @moduledoc """
  `connection: close` on every answer sent before the request's body was
  read: a refusal (401, 403, 404, 415, 429), `/healthz`, or an error while
  reading it. Without it Bandit keeps the connection alive and drains the
  unread body first, up to its own 8 MB default, whatever the route's limit:
  a client with no credential could make the healer hold that much per
  connection.

  The first plug of the approvals API and of HTTP ingest. A route marks the
  body as read (`read/1`) once it has all of it; a request that declares no
  body (no `transfer-encoding`, no or a zero `content-length`) has nothing
  to drain and stays alive.
  """
  @behaviour Plug

  import Plug.Conn

  alias Healer.HTTP.Watchdog

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts), do: register_before_send(conn, &close_unless_read/1)

  @doc """
  Marks the request's body as read in full: the request is in, so its
  connection's deadline (`Healer.HTTP.Watchdog`) no longer runs while it
  is handled.
  """
  @spec read(Plug.Conn.t()) :: Plug.Conn.t()
  def read(conn) do
    Watchdog.disarm()
    put_private(conn, :heals_body_read, true)
  end

  @doc "`connection: close` on `conn`'s response."
  @spec close(Plug.Conn.t()) :: Plug.Conn.t()
  def close(conn), do: put_resp_header(conn, "connection", "close")

  defp close_unless_read(conn) do
    if conn.private[:heals_body_read] == true or no_body?(conn),
      do: conn,
      else: close(conn)
  end

  @doc "Whether `conn`'s request declares no body."
  @spec no_body?(Plug.Conn.t()) :: boolean()
  def no_body?(conn) do
    get_req_header(conn, "transfer-encoding") == [] and
      get_req_header(conn, "content-length") in [[], ["0"]]
  end
end
