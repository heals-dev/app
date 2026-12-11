defmodule HealProbe.Link do
  @moduledoc """
  The probe's connection to the healer (`docs/14-protocol.md`).

  It dials out, opens one `ProbeLink.Connect` stream, sends `Hello` with the
  patient's remedies, and waits for `Welcome`. Then it carries signal batches
  and heartbeats. A reader process consumes the healer's replies. On any
  failure it reconnects with exponential backoff and jitter; the collector
  keeps buffering meanwhile.

  **Delivery.** When the healer acknowledges batches (protocol 1.2, it says so
  in `Welcome`), every batch carries a `batch_id` and stays pending until its
  `BatchAck`. After a reconnect the pending batches are sent again, in order;
  an ack with `retry` sends the batch again at the next heartbeat. The healer
  ignores signals it already has, so a resend never counts twice. Pending
  batches are bounded (`:max_pending`, default #{64}): past it the oldest is
  dropped and reported in the next batch's `dropped`. They live in memory, so
  a restart of the patient loses them.

  With `tls: [certfile:, keyfile:, cacertfile:]` the link uses mutual TLS: the
  certificate names this probe's patient, and the CA pins the healer. Without
  TLS nothing proves the healer is the healer, so plaintext needs an explicit
  `insecure_loopback: true` and a loopback healer address (local development);
  otherwise the link refuses to start.

  Work the healer asks for is bounded: at most #{4} treatments and #{4} queries
  at once, at most #{60} queries a minute, and refusals are logged at most
  #{10} times a minute (the rest are counted in the next log line).
  """
  use GenServer

  require Logger

  alias HealProtocol.Convert
  alias Heals.V1

  @min_backoff 500
  @max_queries 4
  @max_treatments 4
  @default_heartbeat_ms 15_000
  @max_heartbeat_seconds 3600
  @query_timeout 2_000
  @max_backoff 30_000
  @max_pending 64
  @max_queries_per_minute 60
  @max_refusal_logs_per_minute 10
  @minute_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sends a batch if connected; otherwise `{:error, :not_connected}`."
  @spec send_batch([HealCore.Signal.t()], non_neg_integer()) :: :ok | {:error, term()}
  def send_batch(signals, dropped) do
    case Process.whereis(__MODULE__) do
      nil -> {:error, :not_connected}
      pid -> GenServer.call(pid, {:send, signals, dropped})
    end
  end

  @doc "`:ready`, `:connecting` or `:disconnected`, the session id, whether the healer acknowledges batches, and batches awaiting an ack."
  @spec status() :: %{
          status: atom(),
          session_id: String.t() | nil,
          acks: boolean(),
          pending: non_neg_integer()
        }
  def status, do: GenServer.call(__MODULE__, :status)

  @impl true
  def init(opts) do
    addr = Keyword.fetch!(opts, :healer)
    tls = Keyword.get(opts, :tls)

    cond do
      tls != nil -> start(opts, addr, tls)
      not loopback?(addr) -> {:stop, {:plaintext_needs_loopback, addr}}
      Keyword.get(opts, :insecure_loopback) != true -> {:stop, {:plaintext_needs_opt_in, addr}}
      true -> start(opts, addr, tls)
    end
  end

  defp start(opts, addr, tls) do
    Process.flag(:trap_exit, true)
    send(self(), :connect)

    {:ok,
     %{
       addr: addr,
       patient: Keyword.fetch!(opts, :patient),
       tls: tls,
       status: :disconnected,
       channel: nil,
       stream: nil,
       reader: nil,
       session_id: nil,
       heartbeat_ms: @default_heartbeat_ms,
       # One heartbeat timer per link: the tag of the current session's chain.
       heartbeat_tag: nil,
       heartbeat_timer: nil,
       query_times: [],
       refusal_logs: [],
       refusals_unlogged: 0,
       queries: %{},
       treatments: MapSet.new(),
       backoff: @min_backoff,
       # Delivery acknowledgements (see moduledoc).
       acks?: false,
       next_batch: 1,
       pending: %{},
       resend: MapSet.new(),
       lost: 0,
       max_pending: Keyword.get(opts, :max_pending, @max_pending)
     }}
  end

  @impl true
  def handle_call({:send, signals, dropped}, _from, %{status: :ready} = s) do
    batch = %V1.SignalBatch{
      signals: Enum.map(signals, &Convert.signal_to_wire/1),
      dropped: dropped + s.lost
    }

    if s.acks? do
      # From here the link owns the batch: it is sent again until acknowledged.
      batch = %{batch | batch_id: s.next_batch}
      s = %{s | next_batch: s.next_batch + 1, lost: 0} |> keep(batch)

      case transmit(s, {:signals, batch}) do
        {:ok, s} -> {:reply, :ok, s}
        {:error, _reason, s} -> {:reply, :ok, s}
      end
    else
      case transmit(%{s | lost: 0}, {:signals, batch}) do
        {:ok, s} -> {:reply, :ok, s}
        {:error, reason, s} -> {:reply, {:error, reason}, %{s | lost: s.lost + batch.dropped}}
      end
    end
  end

  def handle_call({:send, _, _}, _from, s), do: {:reply, {:error, :not_connected}, s}

  def handle_call(:status, _from, s),
    do:
      {:reply,
       %{status: s.status, session_id: s.session_id, acks: s.acks?, pending: map_size(s.pending)},
       s}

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
    hb = heartbeat_ms(w.heartbeat_seconds)

    s = %{
      (s
       |> cancel_heartbeat()
       |> schedule_heartbeat(make_ref(), hb))
      | status: :ready,
        session_id: w.session_id,
        heartbeat_ms: hb,
        backoff: @min_backoff,
        acks?: w.protocol_version != "" and HealProtocol.compatible?(w.protocol_version)
    }

    {:noreply, resend_pending(s)}
  end

  def handle_info({:reply, {:batch_ack, ack}}, s) do
    if ack.retry and Map.has_key?(s.pending, ack.batch_id) do
      {:noreply, %{s | resend: MapSet.put(s.resend, ack.batch_id)}}
    else
      {:noreply,
       %{
         s
         | pending: Map.delete(s.pending, ack.batch_id),
           resend: MapSet.delete(s.resend, ack.batch_id)
       }}
    end
  end

  def handle_info({:reply, {:refusal, r}}, s) do
    Logger.warning("heal_probe: healer refused this probe: #{r.reason} (#{r.detail})")
    {:noreply, s |> disconnect() |> retry(@max_backoff)}
  end

  # A read-only question from the healer, answered in a separate process with
  # a deadline; at most @max_queries at once. A crash or a timeout is answered
  # as an error; an answer that arrives after its deadline is dropped.
  def handle_info({:reply, {:query, q}}, s) do
    cond do
      Map.has_key?(s.queries, q.query_id) ->
        {:noreply, answer(s, q.query_id, {:error, "duplicate query_id"})}

      map_size(s.queries) >= @max_queries ->
        {:noreply, answer(s, q.query_id, {:error, "busy"})}

      true ->
        now = System.monotonic_time(:millisecond)
        recent = Enum.filter(s.query_times, &(now - &1 < @minute_ms))

        if length(recent) >= @max_queries_per_minute do
          {:noreply, answer(%{s | query_times: recent}, q.query_id, {:error, "rate limited"})}
        else
          start_query(%{s | query_times: [now | recent]}, q)
        end
    end
  end

  # A signed treatment step: admitted and run by HealProbe.Executor in its
  # own process, so the link keeps reading; the result goes back on the stream.
  # At most @max_treatments run at once; past that a step is refused as
  # rate limited, without starting anything.
  def handle_info({:reply, {:treatment, %V1.TreatmentRequest{envelope: envelope}}}, s)
      when not is_struct(envelope, V1.SignedEnvelope) do
    # No envelope (or not one): nothing to admit. Refused, never crashes.
    send(
      self(),
      {:treatment_done, HealProbe.Executor.refuse(%V1.SignedEnvelope{}, :bad_signature)}
    )

    {:noreply, log_refusal(s, :bad_signature)}
  end

  def handle_info({:reply, {:treatment, %V1.TreatmentRequest{envelope: envelope}}}, s) do
    if MapSet.size(s.treatments) >= @max_treatments do
      send(self(), {:treatment_done, HealProbe.Executor.refuse(envelope, :rate_limited)})
      {:noreply, log_refusal(s, :rate_limited)}
    else
      link = self()
      # The step must have been issued for this session (protocol 1.3).
      session_id = s.session_id

      {pid, _ref} =
        spawn_monitor(fn ->
          send(link, {:treatment_done, HealProbe.Executor.handle(envelope, session_id)})
        end)

      {:noreply, %{s | treatments: MapSet.put(s.treatments, pid)}}
    end
  end

  def handle_info({:reply, _other}, s), do: {:noreply, s}

  def handle_info({:treatment_done, result}, %{status: :ready} = s) do
    case transmit(s, {:treatment_result, result}) do
      {:ok, s} -> {:noreply, s}
      {:error, _reason, s} -> {:noreply, s}
    end
  end

  def handle_info({:treatment_done, result}, s) do
    Logger.warning(
      "heal_probe: treatment #{result.treatment_id} finished while disconnected; result not sent"
    )

    {:noreply, s}
  end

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

  def handle_info({:heartbeat, tag}, %{status: :ready, heartbeat_tag: tag} = s) do
    s = schedule_heartbeat(s, tag, s.heartbeat_ms)

    case transmit(s, {:heartbeat, %V1.Heartbeat{at: Convert.timestamp(DateTime.utc_now())}}) do
      {:ok, s} -> {:noreply, resend_retries(s)}
      {:error, _reason, s} -> {:noreply, s}
    end
  end

  # A tick from an older session's timer, or while disconnected: dropped.
  def handle_info({:heartbeat, _tag}, s), do: {:noreply, s}

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{reader: pid} = s) do
    {:noreply, s |> disconnect() |> retry()}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{treatments: running} = s) do
    {:noreply, %{s | treatments: MapSet.delete(running, pid)}}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    disconnect(s)
    :ok
  end

  defp schedule_heartbeat(s, tag, ms),
    do: %{
      s
      | heartbeat_tag: tag,
        heartbeat_timer: Process.send_after(self(), {:heartbeat, tag}, ms)
    }

  defp cancel_heartbeat(%{heartbeat_timer: nil} = s), do: s

  defp cancel_heartbeat(s) do
    Process.cancel_timer(s.heartbeat_timer)
    %{s | heartbeat_timer: nil, heartbeat_tag: nil}
  end

  # Refusals are logged at most @max_refusal_logs_per_minute times a minute;
  # the rest are counted and reported with the next line that is logged.
  defp log_refusal(s, reason) do
    now = System.monotonic_time(:millisecond)
    recent = Enum.filter(s.refusal_logs, &(now - &1 < @minute_ms))

    if length(recent) < @max_refusal_logs_per_minute do
      more = if s.refusals_unlogged > 0, do: " (#{s.refusals_unlogged} more not logged)", else: ""
      Logger.warning("heal_probe: treatment refused by the link: #{reason}#{more}")
      %{s | refusal_logs: [now | recent], refusals_unlogged: 0}
    else
      %{s | refusal_logs: recent, refusals_unlogged: s.refusals_unlogged + 1}
    end
  end

  defp start_query(s, q) do
    link = self()
    args = HealProtocol.JSON.from_struct(q.args)
    worker = spawn(fn -> send(link, {:query_done, q.query_id, run_query(q.name, args)}) end)
    Process.send_after(self(), {:query_deadline, q.query_id}, @query_timeout)
    {:noreply, %{s | queries: Map.put(s.queries, q.query_id, worker)}}
  end

  # The healer's heartbeat interval, in milliseconds: 0 (unset) means the
  # default, and any other value is held to 1..3600 s, so a hostile or broken
  # Welcome can't make send_after fail.
  @doc false
  @spec heartbeat_ms(non_neg_integer()) :: pos_integer()
  def heartbeat_ms(0), do: @default_heartbeat_ms

  def heartbeat_ms(seconds),
    do: seconds |> max(1) |> min(@max_heartbeat_seconds) |> Kernel.*(1000)

  defp connect_opts(nil), do: [adapter: GRPC.Client.Adapters.Mint]

  # mTLS: our client certificate proves who we are; the CA, the host name and
  # the healer's identity (a URI SAN, `spiffe://heals.dev/healer` unless
  # `tls: [healer_id: ...]` says otherwise) pin the healer.
  defp connect_opts(tls) do
    healer_id = Keyword.get(tls, :healer_id, HealProtocol.TLS.healer_id())

    ssl =
      [
        certfile: Keyword.fetch!(tls, :certfile),
        keyfile: Keyword.fetch!(tls, :keyfile),
        cacertfile: Keyword.fetch!(tls, :cacertfile),
        verify: :verify_peer
      ] ++ HealProtocol.TLS.probe_ssl_opts() ++ HealProtocol.TLS.verify_healer(healer_id)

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

  # Bounded: past max_pending the oldest batch is given up and its signals are
  # reported as dropped in the next batch.
  defp keep(s, batch) do
    s = %{s | pending: Map.put(s.pending, batch.batch_id, batch)}

    if map_size(s.pending) > s.max_pending do
      oldest = s.pending |> Map.keys() |> Enum.min()
      {gone, pending} = Map.pop(s.pending, oldest)

      Logger.warning(
        "heal_probe: no ack for batch #{oldest}; #{length(gone.signals)} signals dropped"
      )

      %{
        s
        | pending: pending,
          resend: MapSet.delete(s.resend, oldest),
          lost: s.lost + length(gone.signals) + gone.dropped
      }
    else
      s
    end
  end

  # After Welcome: everything still pending goes again, oldest first. A healer
  # that no longer acknowledges gets them once, without ids.
  defp resend_pending(s) do
    batches = s.pending |> Map.values() |> Enum.sort_by(& &1.batch_id)

    s =
      if s.acks?, do: %{s | resend: MapSet.new()}, else: %{s | pending: %{}, resend: MapSet.new()}

    batches = if s.acks?, do: batches, else: Enum.map(batches, &%{&1 | batch_id: 0})
    send_all(s, batches)
  end

  defp resend_retries(s) do
    batches = s.resend |> Enum.sort() |> Enum.flat_map(&List.wrap(s.pending[&1]))
    send_all(%{s | resend: MapSet.new()}, batches)
  end

  # Sends in order; stops at the first failure (the link is then reconnecting).
  defp send_all(s, batches) do
    Enum.reduce_while(batches, s, fn batch, acc ->
      case transmit(acc, {:signals, batch}) do
        {:ok, acc} -> {:cont, acc}
        {:error, _reason, acc} -> {:halt, acc}
      end
    end)
  end

  defp transmit(s, body) do
    {:ok, %{s | stream: GRPC.Stub.send_request(s.stream, %V1.ProbeMessage{body: body})}}
  rescue
    e -> {:error, e, s |> disconnect() |> retry()}
  end

  defp disconnect(s) do
    s = cancel_heartbeat(s)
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

  # Plaintext is only for a healer on this machine: localhost, 127.0.0.0/8
  # or ::1. Anything else needs `tls:`.
  @doc false
  @spec loopback?(String.t()) :: boolean()
  def loopback?(addr) when is_binary(addr) do
    host =
      case Regex.run(~r/^\[([^\]]+)\](?::\d+)?$/, addr) do
        [_, v6] -> v6
        nil -> if addr =~ "::", do: addr, else: addr |> String.split(":") |> hd()
      end

    host == "localhost" or
      case :inet.parse_address(to_charlist(host)) do
        {:ok, {127, _, _, _}} -> true
        {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
        _ -> false
      end
  end

  def loopback?(_), do: false
end
