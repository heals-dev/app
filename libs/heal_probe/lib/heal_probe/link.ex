defmodule HealProbe.Link do
  @moduledoc """
  The probe's connection to the healer (`docs/14-protocol.md`).

  It dials out, opens one `ProbeLink.Connect` stream, sends `Hello` with the
  patient's remedies, and waits for `Welcome`. Then it carries signal batches
  and heartbeats. A reader process consumes the healer's replies. On any
  failure it reconnects with exponential backoff and jitter; the backoff is
  reset only by a session that lasted a minute. Before the `Welcome` only a
  `Welcome` or a `Refusal` may come: anything else is a misbehaving peer, and
  the link reconnects. The collector keeps buffering meanwhile.

  **Delivery.** When the healer acknowledges batches (protocol 1.2, it says so
  in `Welcome`), every batch carries a `batch_id` and stays pending until its
  `BatchAck`. After a reconnect the pending batches are sent again, in order;
  an ack with `retry` sends the batch again at the next heartbeat. The healer
  ignores signals it already has, so a resend never counts twice. Pending
  batches are bounded (`:max_pending`, default #{64}, and
  `:max_pending_bytes` encoded, default #{8} MiB, as in the Go link): past
  either the oldest is dropped and reported in the next batch's `dropped`. A batch is sent at most
  #{5} times (the first send and the resends), then given up the same way. They live in memory, so
  a restart of the patient loses them.

  **Results.** When the healer speaks 1.4, every treatment result carries
  the session its step arrived on and is kept until the healer's
  `ResultAck`, also one that finished while the link was down. After a
  reconnect the kept results go again, unchanged and oldest first, right
  after the `Welcome` and before the pending batches. At most #{16} are kept,
  none for more than #{10} minutes; past either the oldest is given up.

  With `tls: [certfile:, keyfile:, cacertfile:]` the link uses mutual TLS: the
  certificate names this probe's patient, and the CA pins the healer. Without
  TLS nothing proves the healer is the healer, so plaintext needs an explicit
  `insecure_loopback: true` and a loopback healer address (local development);
  otherwise the link refuses to start.

  **Session.** Each connection's `Hello` carries 16 fresh random bytes
  (`probe_nonce`); a `Welcome` whose session id doesn't start with their hex
  and a "." is not for this connection, and the link drops it and reconnects.
  So a session id, and every step signed for it, belongs to one connection,
  whoever answers as the healer. Connecting (TCP and TLS) and waiting for the
  `Welcome` each have a deadline (#{10} s); past it the link reconnects.

  **Batches** are bounded in size too: a signal over 64 KiB once encoded, or
  one that can't be encoded, is dropped and counted; a batch is cut into
  batches of at most 1 MiB.

  Work the healer asks for is bounded: at most #{4} treatments and #{4} queries
  at once (one `supervision_tree` among them), at most #{60} queries a minute, and refusals (with results that
  finished while disconnected) are logged at most #{10} times a minute (the
  rest are counted in the next log line).

  **Inbound messages** are handed from the reader to the link one at a time:
  the reader waits until the link has taken each one (at most #{30} s), so the
  link's mailbox holds at most one of the healer's messages, and a link that
  stops consuming (a send the healer gives no window) makes the reader stop
  reading too. A link that takes longer than that, or a healer that sends more
  than #{1200} messages a minute, is a misbehaving peer: the connection is
  closed and reconnected, which drops whatever it had buffered.

  Below the reader, grpc decodes and queues the healer's messages as they
  arrive. `HealProbe.Link.Inbound`, the stream's codec, checks each one on the
  wire before it is decoded (a repeated singular message field, which the
  decoder would merge in quadratic time, is refused, and so is one over
  #{64} KiB) and bounds that queue (#{64} messages, #{1} MiB): past either, the stream is reset and the link
  reconnects. A message that is still arriving is bounded too: one whose
  length prefix declares more than #{64} KiB is refused at the prefix, and
  one that stays incomplete for more than #{5} s closes the stream.
  """
  use GenServer

  require Logger

  alias HealProbe.Clean
  alias HealProbe.Link.Inbound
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
  # Treatment results kept until the healer acknowledges them (protocol 1.4).
  @max_kept_results 16
  @kept_result_ms 10 * 60_000
  @max_pending_bytes 8 * 1024 * 1024
  @max_batch_attempts 5
  @max_queries_per_minute 60
  @max_refusal_logs_per_minute 10
  @minute_ms 60_000
  @connect_timeout 10_000
  # grpc applies one limit to what is sent and received: it must fit a batch
  # (at most 1 MiB). What the healer sends is held to 64 KiB by the codec.
  @max_message_bytes 2 * 1024 * 1024
  @welcome_timeout 10_000
  @max_signal_bytes 64 * 1024
  @max_batch_bytes 1024 * 1024
  @send_timeout 15_000
  @handoff_timeout 30_000
  @max_inbound_per_minute 1200
  @max_refused 1_000
  # A message from the healer that has begun to arrive must be complete
  # within this (checked every @partial_check_ms), as on the healer's side.
  @message_timeout 5_000
  @partial_check_ms 1_000
  # A session must last this long before its end resets the backoff.
  @settled_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Sends a batch if connected; otherwise `{:error, :not_connected}`. A link
  that doesn't answer in time (a stalled stream) is `{:error, :timeout}`,
  never an exit in the caller.
  """
  @spec send_batch([HealCore.Signal.t()], non_neg_integer(), timeout()) ::
          :ok | {:error, term()}
  def send_batch(signals, dropped, timeout \\ @send_timeout) do
    case Process.whereis(__MODULE__) do
      nil -> {:error, :not_connected}
      pid -> GenServer.call(pid, {:send, signals, dropped}, timeout)
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :not_connected}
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
      tls != nil ->
        start(opts, addr, tls)

      Keyword.get(opts, :insecure_loopback) != true and
          plaintext_target(addr, Keyword.get(opts, :resolver, &resolve/1)) != :error ->
        {:stop, {:plaintext_needs_opt_in, addr}}

      true ->
        # A name is resolved once, every address it gives must be loopback,
        # and the link dials that address, never the name again.
        case plaintext_target(addr, Keyword.get(opts, :resolver, &resolve/1)) do
          {:ok, dial} -> start(opts, dial, nil)
          :error -> {:stop, {:plaintext_needs_loopback, addr}}
        end
    end
  end

  defp start(opts, addr, tls) do
    Process.flag(:trap_exit, true)

    # The largest message grpc sends or buffers: its own default is 2 GiB.
    # It is an application-wide grpc setting, so an app that set its own keeps
    # it. A message from the healer is refused past 64 KiB whatever this is
    # (HealProbe.Link.Inbound).
    if Application.get_env(:grpc, :max_message_length) == nil,
      do: Application.put_env(:grpc, :max_message_length, @max_message_bytes)

    connect_tag = make_ref()
    send(self(), {:connect, connect_tag})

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
       inbound_partial: nil,
       # An atomic, 1 while the session lives: a treatment checks it before it
       # runs, so one still queued when the session ends never does.
       session_live: nil,
       probe_nonce: nil,
       welcome_tag: nil,
       heartbeat_ms: @default_heartbeat_ms,
       # One heartbeat timer per link: the tag of the current session's chain.
       heartbeat_tag: nil,
       heartbeat_timer: nil,
       query_times: [],
       refusal_logs: [],
       refusals_unlogged: 0,
       queries: %{},
       # The id of the supervision_tree query running, if any.
       tree_query: nil,
       treatments: MapSet.new(),
       # Digests of the envelopes refused here this session (handle_info/2).
       refused: MapSet.new(),
       backoff: @min_backoff,
       # One reconnect timer per link (retry/2): a {:connect, tag} with
       # another tag is stale and ignored.
       connect_tag: connect_tag,
       connect_timer: nil,
       # When the current session was welcomed (retry/2).
       welcomed_at: nil,
       # Delivery acknowledgements (see moduledoc).
       acks?: false,
       next_batch: 1,
       pending: %{},
       resend: MapSet.new(),
       attempts: %{},
       lost: 0,
       max_pending: Keyword.get(opts, :max_pending, @max_pending),
       max_pending_bytes: Keyword.get(opts, :max_pending_bytes, @max_pending_bytes),
       # The encoded bytes of each pending batch's signals, by batch id.
       pending_bytes: %{},
       # Results kept until acknowledged (1.4): {{treatment_id, step}, kept_at, result}, oldest first.
       result_acks?: false,
       kept_results: []
     }}
  end

  @impl true
  def handle_call({:send, signals, dropped}, _from, %{status: :ready} = s) do
    {wire, unsendable} = wire_signals(signals)

    if unsendable > 0,
      do: Logger.warning("heal_probe: #{unsendable} signals too large or unencodable; dropped")

    chunks = chunk_sized(wire)
    [first | rest] = Enum.map(chunks, &%V1.SignalBatch{signals: elem(&1, 0), dropped: 0})
    batches = [%{first | dropped: dropped + s.lost + unsendable} | rest]

    if s.acks? do
      # From here the link owns the batches: each is sent again until acknowledged.
      {s, kept} =
        batches
        |> Enum.zip(Enum.map(chunks, &elem(&1, 1)))
        |> Enum.reduce({%{s | lost: 0}, []}, fn {b, bytes}, {acc, kept} ->
          b = %{b | batch_id: acc.next_batch}
          {%{acc | next_batch: acc.next_batch + 1} |> keep(b, bytes), [b | kept]}
        end)

      {:reply, :ok, send_all(s, Enum.reverse(kept))}
    else
      send_unacked(%{s | lost: 0}, batches)
    end
  end

  def handle_call({:send, _, _}, _from, s), do: {:reply, {:error, :not_connected}, s}

  # A message from the healer, from the reader of the current connection (the
  # reader waits for this reply: backpressure). A late one from an older
  # connection's reader is dropped.
  def handle_call({:healer_message, body}, {pid, _tag}, %{reader: pid} = s) do
    {:noreply, s} = handle_info({:reply, body}, s)
    {:reply, :ok, s}
  end

  def handle_call({:healer_message, _body}, _from, s), do: {:reply, :ok, s}

  def handle_call(:status, _from, s),
    do:
      {:reply,
       %{
         status: s.status,
         session_id: s.session_id,
         acks: s.acks?,
         pending: map_size(s.pending),
         kept_results: length(Map.get(s, :kept_results, []))
       }, s}

  @impl true
  def handle_info({:connect, tag}, %{status: :disconnected, connect_tag: tag} = s) do
    nonce = :crypto.strong_rand_bytes(16)

    partial = Inbound.partial_tracker()

    with {:ok, channel} <- GRPC.Stub.connect(s.addr, connect_opts(s.tls)),
         {:ok, stream} <- open_stream(channel, s, nonce, partial) |> closing_on_error(channel) do
      link = self()
      {reader, _ref} = spawn_monitor(fn -> read(stream, link) end)
      tag = make_ref()
      Process.send_after(self(), {:welcome_deadline, tag}, @welcome_timeout)
      Process.send_after(self(), {:partial_check, partial}, @partial_check_ms)

      {:noreply,
       %{
         s
         | status: :connecting,
           channel: channel,
           stream: stream,
           reader: reader,
           probe_nonce: nonce,
           welcome_tag: tag,
           inbound_partial: partial
       }}
    else
      error ->
        Logger.debug("heal_probe: healer #{s.addr} unreachable: #{Clean.quoted(error)}")
        {:noreply, retry(s)}
    end
  end

  def handle_info({:connect, _tag}, s), do: {:noreply, s}

  # No Welcome in time: the healer (or whatever answered) is stalled.
  def handle_info({:welcome_deadline, tag}, %{status: :connecting, welcome_tag: tag} = s) do
    Logger.warning(
      "heal_probe: no Welcome from #{s.addr} within #{@welcome_timeout} ms; reconnecting"
    )

    {:noreply, s |> disconnect() |> retry()}
  end

  def handle_info({:welcome_deadline, _tag}, s), do: {:noreply, s}

  # A message from the healer that has begun to arrive and stayed incomplete
  # for longer than @message_timeout: its bytes are held, and grpc does work
  # for each frame of it, so the stream is closed (`HealProbe.Link.Inbound`).
  # Only for the live connection: disconnect/1 clears the tracker, so a check
  # left over from a closed one does nothing (no second reconnect chain).
  def handle_info({:partial_check, partial}, %{inbound_partial: partial, status: status} = s)
      when partial != nil and status != :disconnected do
    since = Inbound.partial_since(partial)

    if since != nil and System.monotonic_time(:millisecond) - since > @message_timeout do
      Logger.warning(
        "heal_probe: healer #{s.addr} misbehaved (a message stayed incomplete for #{@message_timeout} ms); reconnecting"
      )

      {:noreply, s |> disconnect() |> retry()}
    else
      Process.send_after(self(), {:partial_check, partial}, @partial_check_ms)
      {:noreply, s}
    end
  end

  def handle_info({:partial_check, _partial}, s), do: {:noreply, s}

  # Before the Welcome only a Welcome or a Refusal may come, as in the Go
  # link: anything else (a step, a query, an ack) is a misbehaving peer, and
  # the link reconnects with backoff without acting on it.
  def handle_info({:reply, body}, %{status: :connecting} = s)
      when not (is_tuple(body) and elem(body, 0) in [:welcome, :refusal]) do
    kind = if is_tuple(body), do: elem(body, 0), else: :empty

    Logger.warning(
      "heal_probe: healer #{s.addr} misbehaved (#{kind} before Welcome); reconnecting"
    )

    {:noreply, s |> disconnect() |> retry()}
  end

  def handle_info({:reply, {:welcome, w}}, s) do
    if own_session?(w.session_id, s.probe_nonce),
      do: welcome(w, s),
      else: foreign_welcome(w, s)
  end

  def handle_info({:reply, {:result_ack, ack}}, s) do
    key = {ack.treatment_id, ack.step_index}
    kept = Enum.reject(Map.get(s, :kept_results, []), &(elem(&1, 0) == key))
    {:noreply, Map.put(s, :kept_results, kept)}
  end

  def handle_info({:reply, {:batch_ack, ack}}, s) do
    if ack.retry and Map.has_key?(s.pending, ack.batch_id) do
      {:noreply, %{s | resend: MapSet.put(s.resend, ack.batch_id)}}
    else
      s = %{
        s
        | pending: Map.delete(s.pending, ack.batch_id),
          resend: MapSet.delete(s.resend, ack.batch_id)
      }

      {:noreply, forget_attempts(s, ack.batch_id)}
    end
  end

  # Logged the first time and every 100th, as in the SDKs: the link retries
  # for good, and the healer's strings are not to fill the log.
  def handle_info({:reply, {:refusal, r}}, s) do
    n = Map.get(s, :hello_refusals, 0) + 1

    if n == 1 or rem(n, 100) == 0 do
      Logger.warning(
        "heal_probe: healer refused this probe: #{Clean.quoted(r.reason)} (#{Clean.quoted(r.detail)}); refusals: #{n}"
      )
    end

    {:noreply, s |> Map.put(:hello_refusals, n) |> disconnect() |> retry(@max_backoff)}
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

      # One supervision_tree at a time: each makes an application
      # supervisor answer, and one it is still answering isn't stopped by
      # the query's deadline.
      q.name == "supervision_tree" and Map.has_key?(s.queries, Map.get(s, :tree_query)) ->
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

  #
  # A step refused here was never verified, so its nonce isn't spent; the
  # envelope is remembered instead (its payload's digest, for the session),
  # and sent again it is refused as a replay: the healer was told it didn't
  # run, so it never runs later. Past @max_refused such envelopes in one
  # session the session ends, so what is remembered stays bounded.
  def handle_info({:reply, {:treatment, %V1.TreatmentRequest{envelope: envelope}}}, s) do
    refused = Map.get(s, :refused, MapSet.new())
    digest = :crypto.hash(:sha256, envelope.payload || "")

    cond do
      MapSet.member?(refused, digest) ->
        send(self(), {:treatment_done, HealProbe.Executor.refuse(envelope, :replay)})
        {:noreply, log_refusal(s, :replay)}

      MapSet.size(s.treatments) >= @max_treatments ->
        send(self(), {:treatment_done, HealProbe.Executor.refuse(envelope, :rate_limited)})
        s = s |> Map.put(:refused, MapSet.put(refused, digest)) |> log_refusal(:rate_limited)

        if MapSet.size(s.refused) > @max_refused do
          Logger.warning(
            "heal_probe: healer #{s.addr} sent #{@max_refused} steps past the limit in flight; reconnecting"
          )

          {:noreply, s |> disconnect() |> retry()}
        else
          {:noreply, s}
        end

      true ->
        run_treatment(envelope, s)
    end
  end

  def handle_info({:reply, _other}, s), do: {:noreply, s}

  # A step whose outcome is unknown (it overran its deadline) is not
  # answered: the healer times it out and ends the treatment interrupted.
  def handle_info({:treatment_done, :unknown}, s), do: {:noreply, s}

  def handle_info({:treatment_done, result}, %{status: :ready} = s) do
    result = stamped(result, s.session_id)
    s = keep_result(s, result)

    case transmit(s, {:treatment_result, result}) do
      {:ok, s} -> {:noreply, s}
      {:error, _reason, s} -> {:noreply, s}
    end
  end

  # Kept for the next session when the healer speaks 1.4; otherwise lost.
  # Bounded like refusals: a session can end with many results still queued.
  def handle_info({:treatment_done, result}, %{result_acks?: true} = s) do
    {:noreply, keep_result(s, stamped(result, s.session_id))}
  end

  def handle_info({:treatment_done, result}, s) do
    {:noreply,
     log_limited(
       s,
       "treatment #{Clean.quoted(result.treatment_id)} finished while disconnected; result not sent"
     )}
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

  # The stream's response process refused what the healer sent
  # (`HealProbe.Link.Inbound`): grpc has reset the stream.
  def handle_info({:EXIT, pid, {:shutdown, {:misbehaving_peer, why}}}, s) do
    if pid == response_pid(s.stream) do
      Logger.warning(
        "heal_probe: healer #{s.addr} misbehaved (#{Clean.quoted(why)}); reconnecting"
      )

      {:noreply, s |> disconnect() |> retry()}
    else
      {:noreply, s}
    end
  end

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

  defp response_pid(%GRPC.Client.Stream{payload: %{stream_response_pid: pid}}), do: pid
  defp response_pid(_stream), do: nil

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

  defp run_treatment(envelope, s) do
    link = self()
    # The step must have been issued for this session (protocol 1.3).
    session_id = s.session_id
    live = s.session_live
    live? = fn -> live != nil and :atomics.get(live, 1) == 1 and Process.alive?(link) end

    {pid, _ref} =
      spawn_monitor(fn ->
        result = HealProbe.Executor.handle(envelope, session_id, live?)
        send(link, {:treatment_done, stamped(result, session_id)})
      end)

    {:noreply, %{s | treatments: MapSet.put(s.treatments, pid)}}
  end

  defp log_refusal(s, reason), do: log_limited(s, "treatment refused by the link: #{reason}")

  # Refusals and results finished while disconnected are logged at most
  # @max_refusal_logs_per_minute times a minute, together; the rest are
  # counted and reported with the next line that is logged.
  defp log_limited(s, line) do
    now = System.monotonic_time(:millisecond)
    recent = Enum.filter(Map.get(s, :refusal_logs, []), &(now - &1 < @minute_ms))
    unlogged = Map.get(s, :refusals_unlogged, 0)

    if length(recent) < @max_refusal_logs_per_minute do
      more = if unlogged > 0, do: " (#{unlogged} more not logged)", else: ""
      Logger.warning("heal_probe: #{line}#{more}")
      Map.merge(s, %{refusal_logs: [now | recent], refusals_unlogged: 0})
    else
      Map.merge(s, %{refusal_logs: recent, refusals_unlogged: unlogged + 1})
    end
  end

  # The args are healer input: they are read in the worker, so args that
  # don't convert fail only that query, never the link.
  defp start_query(s, q) do
    link = self()
    worker = spawn(fn -> send(link, {:query_done, q.query_id, run_query(q.name, q.args)}) end)
    Process.send_after(self(), {:query_deadline, q.query_id}, @query_timeout)
    s = if q.name == "supervision_tree", do: Map.put(s, :tree_query, q.query_id), else: s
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

  defp welcome(w, s) do
    hb = heartbeat_ms(w.heartbeat_seconds)

    s = end_session(s)
    live = :atomics.new(1, [])
    :atomics.put(live, 1, 1)

    s = %{
      (s
       |> cancel_heartbeat()
       |> schedule_heartbeat(make_ref(), hb))
      | status: :ready,
        session_id: w.session_id,
        session_live: live,
        heartbeat_ms: hb,
        acks?: w.protocol_version != "" and HealProtocol.compatible?(w.protocol_version)
    }

    s = Map.put(s, :result_acks?, HealProtocol.at_least?(w.protocol_version, {1, 4}))

    # A new session: nothing it refused is remembered yet. The backoff is
    # reset only once the session has lasted (retry/2), so a peer that
    # welcomes and then misbehaves at once doesn't get fast reconnects.
    {:noreply,
     s
     |> Map.put(:refused, MapSet.new())
     |> Map.put(:welcomed_at, System.monotonic_time(:millisecond))
     |> resend_results()
     |> then(&if(&1.status == :ready, do: resend_pending(&1), else: &1))}
  end

  defp foreign_welcome(w, s) do
    Logger.warning(
      "heal_probe: Welcome session #{Clean.quoted(w.session_id)} isn't for this connection; reconnecting"
    )

    {:noreply, s |> disconnect() |> retry()}
  end

  @doc false
  # A session id belongs to this connection when it starts with the hex of
  # the nonce this connection's Hello carried, and a ".".
  def own_session?(id, <<_::binary-size(16)>> = nonce) when is_binary(id),
    do: String.starts_with?(id, Base.encode16(nonce, case: :lower) <> ".")

  def own_session?(_id, _nonce), do: false

  # The connect timeout bounds TCP and the TLS handshake (Mint's transport
  # :timeout; grpc's default is :infinity).
  defp connect_opts(nil), do: [adapter: GRPC.Client.Adapters.Mint, adapter_opts: adapter_opts()]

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

    [
      adapter: GRPC.Client.Adapters.Mint,
      adapter_opts: adapter_opts(),
      cred: GRPC.Credential.new(ssl: ssl)
    ]
  end

  defp adapter_opts, do: [transport_opts: [timeout: @connect_timeout, nodelay: true]]

  # The stream's framing is watched (HealProbe.Link.Inbound.watch/2) before
  # the Hello goes out, so before the healer has any reason to answer.
  defp open_stream(channel, s, nonce, partial) do
    hello = %V1.Hello{
      probe_nonce: nonce,
      patient: s.patient,
      probe_kind: "beam",
      probe_version: to_string(Application.spec(:heal_probe, :vsn) || "dev"),
      protocol_version: HealProtocol.version(),
      remedies: Enum.map(remedies(), &Convert.descriptor_to_wire/1),
      queries: HealProbe.Queries.names()
    }

    stream = V1.ProbeLink.Stub.connect(channel, codec: HealProbe.Link.Inbound)

    case Inbound.watch(response_pid(stream), partial) do
      :ok -> {:ok, GRPC.Stub.send_request(stream, %V1.ProbeMessage{body: {:hello, hello}})}
      :error -> {:error, :stream_not_watched}
    end
  rescue
    e -> {:error, e}
  catch
    # A send that times out (the healer grants no HTTP/2 window) exits.
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp remedies do
    HealProbe.Remedies.list()
  catch
    :exit, _ -> []
  end

  # Runs in its own process: blocks on the healer's replies and hands them over.
  defp read(stream, link) do
    case GRPC.Stub.recv(stream, timeout: :infinity) do
      {:ok, replies} -> forward(replies, link)
      {:error, error} -> exit({:stream_error, error})
    end
  end

  @doc false
  # Hands each reply to the link and waits until the link has taken it, so
  # nothing piles up in the link's mailbox and a stalled link stops the
  # reading. A link that doesn't take a message within the handoff timeout,
  # or more than the inbound limit in a minute, ends the reader: the link
  # sees it go down and reconnects.
  def forward(replies, link, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @handoff_timeout)
    limit = Keyword.get(opts, :max_per_minute, @max_inbound_per_minute)

    {_start, _n} =
      Enum.reduce(replies, {System.monotonic_time(:millisecond), 0}, fn
        {:ok, %Inbound{message: %V1.HealerMessage{body: body}} = inbound}, window ->
          window = count_inbound(window, limit)
          hand_over(link, body, timeout)
          Inbound.release(inbound)
          window

        {:ok, %V1.HealerMessage{body: body}}, window ->
          window = count_inbound(window, limit)
          hand_over(link, body, timeout)
          window

        {:error, error}, _window ->
          exit({:stream_error, error})
      end)

    :ok
  end

  defp count_inbound({start, n}, limit) do
    now = System.monotonic_time(:millisecond)

    cond do
      now - start >= @minute_ms -> {now, 1}
      n < limit -> {start, n + 1}
      true -> exit({:misbehaving_peer, :too_many_messages})
    end
  end

  defp hand_over(link, body, timeout) do
    GenServer.call(link, {:healer_message, body}, timeout)
  catch
    :exit, _ -> exit({:misbehaving_peer, :link_stalled})
  end

  defp run_query(name, args) do
    HealProbe.Queries.run(name, HealProtocol.JSON.from_struct(args))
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

  # Bounded: past max_pending batches, or max_pending_bytes of their
  # signals, the oldest batch is given up and its signals are reported as
  # dropped in the next batch. The sizes of batches no longer pending are
  # forgotten here, so they stay bounded by the pending ones.
  defp keep(s, batch, bytes) do
    sizes =
      s
      |> Map.get(:pending_bytes, %{})
      |> Map.take(Map.keys(s.pending))
      |> Map.put(batch.batch_id, bytes)

    s = %{s | pending: Map.put(s.pending, batch.batch_id, batch)}
    s = Map.put(s, :attempts, Map.put(Map.get(s, :attempts, %{}), batch.batch_id, 1))
    trim_pending(Map.put(s, :pending_bytes, sizes))
  end

  defp trim_pending(s) do
    sizes = Map.take(s.pending_bytes, Map.keys(s.pending))
    max_bytes = Map.get(s, :max_pending_bytes, @max_pending_bytes)

    if map_size(s.pending) > s.max_pending or
         (map_size(s.pending) > 0 and Enum.sum(Map.values(sizes)) > max_bytes) do
      s
      |> Map.put(:pending_bytes, sizes)
      |> give_up(s.pending |> Map.keys() |> Enum.min(), "no ack")
      |> trim_pending()
    else
      Map.put(s, :pending_bytes, sizes)
    end
  end

  defp give_up(s, id, why) do
    {gone, pending} = Map.pop(s.pending, id)

    Logger.warning("heal_probe: #{why} for batch #{id}; #{length(gone.signals)} signals dropped")

    %{
      s
      | pending: pending,
        resend: MapSet.delete(s.resend, id),
        lost: s.lost + length(gone.signals) + gone.dropped
    }
    |> forget_attempts(id)
  end

  defp forget_attempts(s, id),
    do: Map.put(s, :attempts, Map.delete(Map.get(s, :attempts, %{}), id))

  # Counts one more send of each batch; one already sent @max_batch_attempts
  # times is given up instead, as in the SDKs.
  defp again(s, batches) do
    {s, out} =
      Enum.reduce(batches, {s, []}, fn b, {s, out} ->
        attempts = Map.get(s, :attempts, %{})
        n = Map.get(attempts, b.batch_id, 1)

        if n >= @max_batch_attempts,
          do: {give_up(s, b.batch_id, "sent #{n} times without an ack"), out},
          else: {Map.put(s, :attempts, Map.put(attempts, b.batch_id, n + 1)), [b | out]}
      end)

    {s, Enum.reverse(out)}
  end

  # The session a result's step arrived on (1.4); kept if already set.
  defp stamped(%V1.TreatmentResult{session_id: sid} = r, session)
       when sid in [nil, ""] and is_binary(session),
       do: %{r | session_id: session}

  defp stamped(r, _session), do: r

  # Keeps a result until its ResultAck (1.4): one per step, at most
  # @max_kept_results, none older than @kept_result_ms.
  defp keep_result(s, r) do
    if Map.get(s, :result_acks?, false) do
      key = {r.treatment_id, r.step_index}
      now = System.monotonic_time(:millisecond)
      kept = s |> Map.get(:kept_results, []) |> fresh(now) |> Enum.reject(&(elem(&1, 0) == key))
      Map.put(s, :kept_results, Enum.take(kept ++ [{key, now, r}], -@max_kept_results))
    else
      s
    end
  end

  defp fresh(kept, now), do: Enum.filter(kept, fn {_, at, _} -> now - at < @kept_result_ms end)

  # After a Welcome: kept results go again, unchanged, before any batch. A
  # healer older than 1.4 acknowledges none, so nothing is kept for it.
  defp resend_results(s) do
    kept =
      if Map.get(s, :result_acks?, false),
        do: fresh(Map.get(s, :kept_results, []), System.monotonic_time(:millisecond)),
        else: []

    Enum.reduce_while(kept, Map.put(s, :kept_results, kept), fn {_, _, r}, acc ->
      case transmit(acc, {:treatment_result, r}) do
        {:ok, acc} -> {:cont, acc}
        {:error, _reason, acc} -> {:halt, acc}
      end
    end)
  end

  # After Welcome: everything still pending goes again, oldest first. A healer
  # that no longer acknowledges gets them once, without ids.
  defp resend_pending(s) do
    batches = s.pending |> Map.values() |> Enum.sort_by(& &1.batch_id)

    if s.acks? do
      {s, batches} = again(%{s | resend: MapSet.new()}, batches)
      send_all(s, batches)
    else
      s = Map.put(%{s | pending: %{}, resend: MapSet.new()}, :attempts, %{})
      send_all(s, Enum.map(batches, &%{&1 | batch_id: 0}))
    end
  end

  defp resend_retries(s) do
    batches = s.resend |> Enum.sort() |> Enum.flat_map(&List.wrap(s.pending[&1]))
    {s, batches} = again(%{s | resend: MapSet.new()}, batches)
    send_all(s, batches)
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

  # Any failure to send, an exception or an exit (a send that times out
  # because the healer grants no HTTP/2 window), is a lost connection: the
  # link disconnects and reconnects with backoff, it never crashes.
  defp transmit(s, body) do
    {:ok, %{s | stream: GRPC.Stub.send_request(s.stream, %V1.ProbeMessage{body: body})}}
  rescue
    e -> {:error, e, s |> disconnect() |> retry()}
  catch
    :exit, reason -> {:error, {:exit, reason}, s |> disconnect() |> retry()}
  end

  # Each signal on the wire, with its encoded size. A signal that can't be
  # encoded (it would fail every batch it is in) or is over the size bound is
  # dropped and counted, never sent.
  defp wire_signals(signals) do
    {kept, bad} =
      Enum.reduce(signals, {[], 0}, fn signal, {kept, bad} ->
        case encoded(signal) do
          {:ok, w, size} when size <= @max_signal_bytes -> {[{w, size} | kept], bad}
          _ -> {kept, bad + 1}
        end
      end)

    {Enum.reverse(kept), bad}
  end

  defp encoded(signal) do
    w = Convert.signal_to_wire(signal)
    {:ok, w, w |> Protobuf.encode() |> byte_size()}
  rescue
    _ -> :error
  end

  @doc false
  # Batches of at most @max_batch_bytes; always at least one, maybe empty, so
  # a count of dropped signals still goes out.
  def chunk(wire), do: wire |> chunk_sized() |> Enum.map(&elem(&1, 0))

  # The same, each batch with the sum of its signals' encoded sizes.
  defp chunk_sized([]), do: [{[], 0}]

  defp chunk_sized(wire) do
    {chunks, last, size} =
      Enum.reduce(wire, {[], [], 0}, fn {w, size}, {chunks, cur, total} ->
        if cur != [] and total + size > @max_batch_bytes,
          do: {[{Enum.reverse(cur), total} | chunks], [w], size},
          else: {chunks, [w | cur], total + size}
      end)

    Enum.reverse([{Enum.reverse(last), size} | chunks])
  end

  # Without acks: sent in order; at the first failure the unsent batches are
  # counted as lost and reported in the next batch.
  defp send_unacked(s, batches) do
    Enum.reduce_while(batches, {:ok, s}, fn b, {:ok, acc} ->
      case transmit(acc, {:signals, b}) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, reason, acc} -> {:halt, {:error, reason, acc, b}}
      end
    end)
    |> case do
      {:ok, s} ->
        {:reply, :ok, s}

      {:error, reason, s, failed} ->
        unsent = Enum.drop_while(batches, &(&1 != failed))
        lost = Enum.reduce(unsent, 0, &(&2 + &1.dropped + length(&1.signals)))
        {:reply, {:error, reason}, %{s | lost: s.lost + lost}}
    end
  end

  defp end_session(%{session_live: nil} = s), do: s

  defp end_session(s) do
    :atomics.put(s.session_live, 1, 0)
    %{s | session_live: nil}
  end

  defp disconnect(s) do
    s = s |> end_session() |> cancel_heartbeat()
    if s.reader && Process.alive?(s.reader), do: Process.exit(s.reader, :kill)
    close(s.channel)
    disconnected(s)
  catch
    _, _ ->
      close(Map.get(s, :channel))
      disconnected(s)
  end

  defp disconnected(s) do
    Map.merge(s, %{
      status: :disconnected,
      channel: nil,
      stream: nil,
      reader: nil,
      session_id: nil,
      inbound_partial: nil
    })
  end

  # A stream that couldn't be opened: its channel is closed before the retry,
  # or grpc's supervisor would keep (and redial) it for good.
  defp closing_on_error({:ok, _} = ok, _channel), do: ok

  defp closing_on_error(error, channel) do
    close(channel)
    error
  end

  @doc false
  # Ends everything a connection left behind: grpc's stream response
  # processes (linked to the link, holding whatever the healer sent but
  # nobody read; grpc stops them only when they are read to the end) and the
  # channel's connection process. The link has one stream at a time, so on
  # a disconnect every such process linked to it is stale.
  @spec close(GRPC.Channel.t() | nil) :: :ok
  def close(channel) do
    {:links, links} = Process.info(self(), :links)

    for pid <- links, is_pid(pid), stream_response?(pid) do
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end

    if channel, do: GRPC.Stub.disconnect(channel)
    :ok
  catch
    _, _ -> :ok
  end

  defp stream_response?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} ->
        Keyword.get(dict, :"$initial_call") ==
          {GRPC.Client.Adapters.Mint.StreamResponseProcess, :init, 1}

      nil ->
        false
    end
  end

  # A session that lasted @settled_ms resets the backoff; one that ended
  # sooner (or a connection never welcomed) keeps doubling it. A link has
  # one reconnect timer: a pending one is cancelled and its tag retired, so
  # two failures in a row never start two reconnect chains.
  defp retry(s, floor \\ 0) do
    welcomed_at = Map.get(s, :welcomed_at)

    settled? =
      welcomed_at != nil and System.monotonic_time(:millisecond) - welcomed_at >= @settled_ms

    s = Map.put(s, :welcomed_at, nil)
    wait = max(if(settled?, do: @min_backoff, else: s.backoff), floor)
    if timer = Map.get(s, :connect_timer), do: Process.cancel_timer(timer)
    tag = make_ref()
    timer = Process.send_after(self(), {:connect, tag}, wait + :rand.uniform(div(wait, 4) + 1))

    Map.merge(s, %{
      status: :disconnected,
      backoff: min(wait * 2, @max_backoff),
      connect_tag: tag,
      connect_timer: timer
    })
  end

  # Plaintext is only for a healer on this machine: 127.0.0.0/8 or ::1, or a
  # name whose every address is one of those. Anything else needs `tls:`.
  @doc false
  @spec loopback?(String.t()) :: boolean()
  def loopback?(addr), do: plaintext_target(addr, &resolve/1) != :error

  @doc false
  # The address to dial for a plaintext healer: a loopback IP as given, or
  # the loopback address a name resolves to (all of its addresses must be
  # loopback). `:error` for anything else.
  @spec plaintext_target(term(), (String.t() -> [:inet.ip_address()])) ::
          {:ok, String.t()} | :error
  def plaintext_target(addr, resolve) when is_binary(addr) do
    {host, port} = split_host(addr)

    case :inet.parse_address(to_charlist(host)) do
      {:ok, ip} ->
        if loopback_ip?(ip), do: {:ok, addr}, else: :error

      _ when host == "" ->
        :error

      _ ->
        host |> resolve.() |> all_loopback(port)
    end
  end

  def plaintext_target(_addr, _resolve), do: :error

  defp all_loopback([first | _] = ips, port) do
    if Enum.all?(ips, &loopback_ip?/1), do: {:ok, join_host(first, port)}, else: :error
  end

  defp all_loopback(_ips, _port), do: :error

  defp split_host(addr) do
    case Regex.run(~r/^\[([^\]]+)\](?::(\d+))?$/, addr) do
      [_, v6, port] -> {v6, port}
      [_, v6] -> {v6, nil}
      nil -> if addr =~ "::", do: {addr, nil}, else: split_port(addr)
    end
  end

  defp split_port(addr) do
    case String.split(addr, ":") do
      [host, port] -> {host, port}
      [host] -> {host, nil}
      _ -> {"", nil}
    end
  end

  defp join_host(ip, port) do
    text = ip |> :inet.ntoa() |> to_string()
    text = if tuple_size(ip) == 8, do: "[" <> text <> "]", else: text
    if port, do: text <> ":" <> port, else: text
  end

  defp loopback_ip?({127, _, _, _}), do: true
  defp loopback_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback_ip?(_), do: false

  defp resolve(host) do
    name = to_charlist(host)

    for family <- [:inet, :inet6],
        {:ok, ips} <- [:inet.getaddrs(name, family)],
        ip <- ips,
        do: ip
  end
end
