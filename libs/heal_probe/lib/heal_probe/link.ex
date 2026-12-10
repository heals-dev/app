defmodule HealProbe.Link do
  @moduledoc """
  The probe's connection to the healer (`docs/14-protocol.md`).

  It dials out, opens one `ProbeLink.Connect` stream, sends `Hello` with the
  patient's remedies, and waits for `Welcome`. Then it carries signal batches
  and heartbeats. A reader process consumes the healer's replies. On any
  failure it reconnects with exponential backoff and jitter; the collector
  keeps buffering meanwhile.

  With `tls: [certfile:, keyfile:, cacertfile:]` the link uses mutual TLS: the
  certificate names this probe's patient, and the CA pins the healer. Without
  it the link is plaintext, which the healer only accepts on loopback.
  """
  use GenServer

  require Logger

  alias HealProtocol.Convert
  alias Heals.V1

  @min_backoff 500
  @max_queries 4
  @query_timeout 2_000
  @max_backoff 30_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sends a batch if connected; otherwise `{:error, :not_connected}`."
  @spec send_batch([HealCore.Signal.t()], non_neg_integer()) :: :ok | {:error, term()}
  def send_batch(signals, dropped) do
    case Process.whereis(__MODULE__) do
      nil -> {:error, :not_connected}
      pid -> GenServer.call(pid, {:send, signals, dropped})
    end
  end

  @doc "`:ready`, `:connecting` or `:disconnected`, and the session id."
  @spec status() :: %{status: atom(), session_id: String.t() | nil}
  def status, do: GenServer.call(__MODULE__, :status)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    send(self(), :connect)

    {:ok,
     %{
       addr: Keyword.fetch!(opts, :healer),
       patient: Keyword.fetch!(opts, :patient),
       tls: Keyword.get(opts, :tls),
       status: :disconnected,
       channel: nil,
       stream: nil,
       reader: nil,
       session_id: nil,
       heartbeat_ms: 15_000,
       queries: %{},
       backoff: @min_backoff
     }}
  end

  @impl true
  def handle_call({:send, signals, dropped}, _from, %{status: :ready} = s) do
    batch = %V1.SignalBatch{
      signals: Enum.map(signals, &Convert.signal_to_wire/1),
      dropped: dropped
    }

    case transmit(s, {:signals, batch}) do
      {:ok, s} -> {:reply, :ok, s}
      {:error, reason, s} -> {:reply, {:error, reason}, s}
    end
  end

  def handle_call({:send, _, _}, _from, s), do: {:reply, {:error, :not_connected}, s}

  def handle_call(:status, _from, s),
    do: {:reply, %{status: s.status, session_id: s.session_id}, s}

  @impl true
  def handle_info(:connect, %{status: :disconnected} = s) do
    with {:ok, channel} <- GRPC.Stub.connect(s.addr, connect_opts(s.tls)),
         {:ok, stream} <- open_stream(channel, s) do
      link = self()
      {reader, _ref} = spawn_monitor(fn -> read(stream, link) end)
      {:noreply, %{s | status: :connecting, channel: channel, stream: stream, reader: reader}}
    else
      error ->
        Logger.debug("heal_probe: healer #{s.addr} unreachable: #{inspect(error)}")
        {:noreply, retry(s)}
    end
  end

  def handle_info(:connect, s), do: {:noreply, s}

  def handle_info({:reply, {:welcome, w}}, s) do
    hb = max(w.heartbeat_seconds, 1) * 1000
    Process.send_after(self(), :heartbeat, hb)

    {:noreply,
     %{s | status: :ready, session_id: w.session_id, heartbeat_ms: hb, backoff: @min_backoff}}
  end

  def handle_info({:reply, {:refusal, r}}, s) do
    Logger.warning("heal_probe: healer refused this probe: #{r.reason} (#{r.detail})")
    {:noreply, s |> disconnect() |> retry(@max_backoff)}
  end

  # A read-only question from the healer, answered in a separate process with
  # a deadline; at most @max_queries at once. A crash or a timeout is answered
  # as an error; an answer that arrives after its deadline is dropped.
  def handle_info({:reply, {:query, q}}, s) do
    if map_size(s.queries) >= @max_queries do
      {:noreply, answer(s, q.query_id, {:error, "busy"})}
    else
      link = self()
      args = HealProtocol.JSON.from_struct(q.args)
      worker = spawn(fn -> send(link, {:query_done, q.query_id, run_query(q.name, args)}) end)
      Process.send_after(self(), {:query_deadline, q.query_id}, @query_timeout)
      {:noreply, %{s | queries: Map.put(s.queries, q.query_id, worker)}}
    end
  end

  def handle_info({:reply, _other}, s), do: {:noreply, s}

  def handle_info({:query_done, id, result}, s) do
    case Map.pop(s.queries, id) do
      {nil, _} -> {:noreply, s}
      {_worker, rest} -> {:noreply, answer(%{s | queries: rest}, id, result)}
    end
  end

  def handle_info({:query_deadline, id}, s) do
    case Map.pop(s.queries, id) do
      {nil, _} ->
        {:noreply, s}

      {worker, rest} ->
        Process.exit(worker, :kill)
        {:noreply, answer(%{s | queries: rest}, id, {:error, "query timed out"})}
    end
  end

  def handle_info(:heartbeat, %{status: :ready} = s) do
    Process.send_after(self(), :heartbeat, s.heartbeat_ms)

    case transmit(s, {:heartbeat, %V1.Heartbeat{at: Convert.timestamp(DateTime.utc_now())}}) do
      {:ok, s} -> {:noreply, s}
      {:error, _reason, s} -> {:noreply, s}
    end
  end

  def handle_info(:heartbeat, s), do: {:noreply, s}

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{reader: pid} = s) do
    {:noreply, s |> disconnect() |> retry()}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    disconnect(s)
    :ok
  end

  defp connect_opts(nil), do: [adapter: GRPC.Client.Adapters.Mint]

  # mTLS: our client certificate proves who we are; the CA pins the healer.
  defp connect_opts(tls) do
    ssl =
      [
        certfile: Keyword.fetch!(tls, :certfile),
        keyfile: Keyword.fetch!(tls, :keyfile),
        cacertfile: Keyword.fetch!(tls, :cacertfile),
        verify: :verify_peer
      ] ++ HealProtocol.TLS.ssl_opts()

    [adapter: GRPC.Client.Adapters.Mint, cred: GRPC.Credential.new(ssl: ssl)]
  end

  defp open_stream(channel, s) do
    hello = %V1.Hello{
      patient: s.patient,
      probe_kind: "beam",
      probe_version: to_string(Application.spec(:heal_probe, :vsn) || "dev"),
      protocol_version: HealProtocol.version(),
      remedies: Enum.map(remedies(), &Convert.descriptor_to_wire/1),
      queries: HealProbe.Queries.names()
    }

    stream = V1.ProbeLink.Stub.connect(channel)
    {:ok, GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: {:hello, hello}})}
  rescue
    e -> {:error, e}
  end

  defp remedies do
    HealProbe.Remedies.list()
  catch
    :exit, _ -> []
  end

  # Runs in its own process: blocks on the healer's replies and forwards them.
  defp read(stream, link) do
    case GRPC.Stub.recv(stream, timeout: :infinity) do
      {:ok, replies} ->
        Enum.each(replies, fn
          {:ok, %V1.HealerMessage{body: body}} -> send(link, {:reply, body})
          {:error, error} -> exit({:stream_error, error})
        end)

      {:error, error} ->
        exit({:stream_error, error})
    end
  end

  defp run_query(name, args) do
    HealProbe.Queries.run(name, args)
  rescue
    _ -> {:error, "query failed"}
  catch
    _, _ -> {:error, "query failed"}
  end

  defp answer(%{status: :ready} = s, id, result) do
    reply =
      case result do
        {:ok, map} ->
          %V1.QueryResult{query_id: id, ok: true, result: HealProtocol.JSON.to_struct(map)}

        {:error, msg} ->
          %V1.QueryResult{query_id: id, ok: false, error: msg}
      end

    case transmit(s, {:query_result, reply}) do
      {:ok, s} -> s
      {:error, _reason, s} -> s
    end
  end

  defp answer(s, _id, _result), do: s

  defp transmit(s, body) do
    {:ok, %{s | stream: GRPC.Stub.send_request(s.stream, %V1.ProbeMessage{body: body})}}
  rescue
    e -> {:error, e, s |> disconnect() |> retry()}
  end

  defp disconnect(s) do
    if s.reader && Process.alive?(s.reader), do: Process.exit(s.reader, :kill)
    if s.channel, do: GRPC.Stub.disconnect(s.channel)
    %{s | status: :disconnected, channel: nil, stream: nil, reader: nil, session_id: nil}
  catch
    _, _ -> %{s | status: :disconnected, channel: nil, stream: nil, reader: nil, session_id: nil}
  end

  defp retry(s, floor \\ 0) do
    wait = max(s.backoff, floor)
    Process.send_after(self(), :connect, wait + :rand.uniform(div(wait, 4) + 1))
    %{s | status: :disconnected, backoff: min(wait * 2, @max_backoff)}
  end
end
