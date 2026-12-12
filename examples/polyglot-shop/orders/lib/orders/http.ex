defmodule Orders.HTTP do
  @moduledoc """
  A tiny HTTP endpoint (plain `:gen_tcp`, one request per connection):

      POST /orders             {"order_id": "...", "amount": 12}: patient zero's
                               pipeline, then checkout; 200, or 502/503 with the
                               failing hop
      GET  /healthz            ok once the checkout hop has been checked
      GET  /status             orders subtree up?, queue depth, dead letters, counts, mode
      POST /fault/crash_loop   a poison order at the head of the queue
      POST /fault/clear        poison removed, orders subtree restarted if down
  """
  use Task, restart: :permanent
  require Logger

  # How long an order may wait in patient zero's queue before the client
  # gets "backed up".
  @queue_wait_ms 1_500

  def start_link(opts),
    do: Task.start_link(__MODULE__, :listen, [Keyword.fetch!(opts, :listen)])

  def listen({ip, port}) do
    {:ok, sock} =
      :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true, ip: ip])

    :persistent_term.put({__MODULE__, :counts}, :counters.new(3, []))
    Logger.info("orders on #{if ip == :any, do: "*", else: :inet.ntoa(ip)}:#{port}")
    accept(sock)
  end

  defp accept(sock) do
    {:ok, conn} = :gen_tcp.accept(sock)
    {:ok, pid} = Task.start(fn -> receive(do: (:go -> serve(conn))) end)
    :ok = :gen_tcp.controlling_process(conn, pid)
    send(pid, :go)
    accept(sock)
  end

  defp serve(conn) do
    with {:ok, req} <- read(conn, ""),
         [head, body] <- String.split(req, "\r\n\r\n", parts: 2),
         [line | _] <- String.split(head, "\r\n", parts: 2) do
      {code, resp} = route(String.split(line, " "), body)
      json = Jason.encode!(resp) <> "\n"

      :gen_tcp.send(conn, [
        "HTTP/1.1 #{code}\r\ncontent-type: application/json\r\n",
        "content-length: #{byte_size(json)}\r\nconnection: close\r\n\r\n",
        json
      ])
    end

    :gen_tcp.close(conn)
  end

  # Reads the headers and a body of Content-Length (at most 8 KiB in all).
  defp read(conn, acc) do
    with {:ok, data} <- :gen_tcp.recv(conn, 0, 5_000) do
      acc = acc <> data

      case String.split(acc, "\r\n\r\n", parts: 2) do
        [head, body] ->
          len =
            case Regex.run(~r/content-length:\s*(\d+)/i, head) do
              [_, n] -> String.to_integer(n)
              nil -> 0
            end

          if byte_size(body) >= len or byte_size(acc) > 8192,
            do: {:ok, acc},
            else: read(conn, acc)

        _ when byte_size(acc) > 8192 ->
          {:ok, acc}

        _ ->
          read(conn, acc)
      end
    end
  end

  defp route(["GET", "/healthz" | _], _),
    do:
      if(Orders.Checkout.checked?(),
        do: {"200 OK", "ok"},
        else: {"503 Service Unavailable", "checking"}
      )

  defp route(["GET", "/status" | _], _), do: {"200 OK", status()}
  defp route(["POST", "/orders" | _], body), do: order(body)

  defp route(["POST", "/fault/crash_loop" | _], _) do
    PatientZero.Faults.inject(:crash_loop)
    Logger.info("fault: poison order at the head of the queue")
    {"200 OK", status()}
  end

  defp route(["POST", "/fault/clear" | _], _) do
    PatientZero.Faults.clear(:crash_loop)

    unless Process.whereis(PatientZero.Orders.Supervisor),
      do: Supervisor.restart_child(Orders.Supervisor, PatientZero.Orders.Supervisor)

    Logger.info("fault: cleared")
    {"200 OK", status()}
  end

  defp route(_, _), do: {"404 Not Found", "not found"}

  defp order(body) do
    count(1)

    params =
      case Jason.decode(body) do
        {:ok, %{} = m} -> m
        _ -> %{}
      end

    order = %{
      id: to_string(params["order_id"] || "ord_#{System.unique_integer([:positive])}"),
      amount: params["amount"] || 10,
      poison: false
    }

    result =
      with :ok <- intake(order),
           {:ok, resp} <- Orders.Checkout.place(order) do
        {"200 OK", Map.put(resp, "order_id", order.id)}
      else
        {:error, hop, reason} -> {"502 Bad Gateway", %{error: reason, hop: hop}}
        {:busy, reason} -> {"503 Service Unavailable", %{error: reason, hop: "orders"}}
      end

    case result do
      {"200 OK", _} -> count(2)
      _ -> count(3)
    end

    result
  end

  # Patient zero's pipeline: the order goes on its queue and its worker takes
  # it off. A poison order at the head holds every order behind it; once the
  # orders supervisor has given up, intake stops.
  defp intake(order) do
    if Process.whereis(PatientZero.Orders.Supervisor) do
      :ok = PatientZero.OrderQueue.push(order)
      wait_processed(order, System.monotonic_time(:millisecond) + @queue_wait_ms)
    else
      {:busy, "order intake stopped: the orders pipeline is down"}
    end
  end

  # patient zero's queue has no membership call, so this reads its state.
  defp wait_processed(order, deadline) do
    cond do
      not :queue.member(order, :sys.get_state(PatientZero.OrderQueue).queue) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        {:busy, "orders backed up: not processed in #{@queue_wait_ms} ms"}

      true ->
        Process.sleep(20)
        wait_processed(order, deadline)
    end
  end

  defp count(i), do: :counters.add(:persistent_term.get({__MODULE__, :counts}), i, 1)
  defp counts(i), do: :counters.get(:persistent_term.get({__MODULE__, :counts}), i)

  defp status do
    link =
      try do
        HealProbe.Link.status().status
      catch
        :exit, _ -> :off
      end

    %{
      service: "orders",
      checkout: Orders.Checkout.mode(),
      orders_running: Process.whereis(PatientZero.Orders.Supervisor) != nil,
      queue_depth: PatientZero.OrderQueue.depth(),
      dead_letters: PatientZero.OrderQueue.dead_letters() |> Enum.map(& &1.id),
      received: counts(1),
      succeeded: counts(2),
      failed: counts(3),
      heals_link: to_string(link),
      tls: Application.get_env(:orders, :tls) != nil
    }
  end
end
