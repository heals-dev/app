defmodule Healer.HTTP.Deadline do
  @moduledoc """
  A request's deadline: its headers and body must be in within
  `request_timeout_ms` (config `:approvals_api` and `:http_ingest`) of the
  request's start. Bandit's `read_timeout` bounds only the silence between
  two reads, so a client sending a byte every few seconds could otherwise
  keep a request open for days, and finish it with whatever it was
  authorised for when it began.

  `start/2` is a plug. On a connection of the listener the deadline is the
  one `Healer.HTTP.Watchdog` keeps (from the accept, or the end of the
  previous answer), which closes the connection when it passes, however
  slowly the bytes come; elsewhere the request starts when its headers are
  in. A route checks `passed?/1` once it has read the body. A request that
  declares no body is in once its headers are.
  """
  @behaviour Plug

  import Plug.Conn

  alias Healer.HTTP.{Close, Watchdog}

  @impl Plug
  def init(listener), do: listener

  @impl Plug
  def call(conn, listener), do: start(conn, listener)

  @doc "Sets `conn`'s deadline from `listener`'s config, unless it has one."
  @spec start(Plug.Conn.t(), atom()) :: Plug.Conn.t()
  def start(%{private: %{heals_deadline: _}} = conn, _listener), do: conn

  def start(conn, listener) do
    at = Watchdog.deadline() || now() + timeout_ms(listener)
    if Close.no_body?(conn), do: Watchdog.disarm()
    put_private(conn, :heals_deadline, at)
  end

  @doc "Whether `conn`'s deadline has passed."
  @spec passed?(Plug.Conn.t()) :: boolean()
  def passed?(%{private: %{heals_deadline: at}}), do: now() >= at
  def passed?(_conn), do: false

  @defaults %{approvals_api: 30_000, http_ingest: 60_000}

  @doc "How long a request on `listener` may take to arrive, in ms."
  @spec timeout_ms(atom()) :: pos_integer()
  def timeout_ms(listener) do
    Application.get_env(:healer, listener, [])[:request_timeout_ms] || @defaults[listener]
  end

  defp now, do: System.monotonic_time(:millisecond)
end
