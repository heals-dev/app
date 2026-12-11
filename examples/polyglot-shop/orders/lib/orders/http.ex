defmodule Orders.HTTP do
  @moduledoc """
  A tiny HTTP endpoint (plain `:gen_tcp`, one request per connection) for the
  playground's fault switch and status:

      GET  /healthz
      GET  /status             orders subtree up?, queue depth, dead letters, probe link
      POST /fault/crash_loop   a poison order at the head of the queue
      POST /fault/clear        poison removed, orders subtree restarted if down
  """
  use Task, restart: :permanent
  require Logger

  def start_link(opts), do: Task.start_link(__MODULE__, :listen, [Keyword.fetch!(opts, :port)])

  def listen(port) do
    {:ok, sock} =
      :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true])

    Logger.info("orders on :#{port}")
    accept(sock)
  end

  defp accept(sock) do
    {:ok, conn} = :gen_tcp.accept(sock)
    {:ok, pid} = Task.start(fn -> serve(conn) end)
    :gen_tcp.controlling_process(conn, pid)
    accept(sock)
  end

  defp serve(conn) do
    with {:ok, data} <- :gen_tcp.recv(conn, 0, 5_000),
         [line | _] <- String.split(data, "\r\n", parts: 2) do
      {code, body} = route(String.split(line, " "))
      json = Jason.encode!(body) <> "\n"

      :gen_tcp.send(conn, [
        "HTTP/1.1 #{code}\r\ncontent-type: application/json\r\n",
        "content-length: #{byte_size(json)}\r\nconnection: close\r\n\r\n",
        json
      ])
    end

    :gen_tcp.close(conn)
  end

  defp route(["GET", "/healthz" | _]), do: {"200 OK", "ok"}
  defp route(["GET", "/status" | _]), do: {"200 OK", status()}

  defp route(["POST", "/fault/crash_loop" | _]) do
    PatientZero.Faults.inject(:crash_loop)
    Logger.info("fault: poison order at the head of the queue")
    {"200 OK", status()}
  end

  defp route(["POST", "/fault/clear" | _]) do
    PatientZero.Faults.clear(:crash_loop)

    unless Process.whereis(PatientZero.Orders.Supervisor),
      do: Supervisor.restart_child(Orders.Supervisor, PatientZero.Orders.Supervisor)

    Logger.info("fault: cleared")
    {"200 OK", status()}
  end

  defp route(_), do: {"404 Not Found", "not found"}

  defp status do
    link = HealProbe.Link.status()

    %{
      service: "orders",
      orders_running: Process.whereis(PatientZero.Orders.Supervisor) != nil,
      queue_depth: PatientZero.OrderQueue.depth(),
      dead_letters: PatientZero.OrderQueue.dead_letters() |> Enum.map(& &1.id),
      heals_link: to_string(link.status),
      tls: Application.get_env(:orders, :tls) != nil
    }
  end
end
