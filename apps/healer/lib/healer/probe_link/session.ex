defmodule Healer.ProbeLink.Session do
  @moduledoc """
  The healer's side of one probe connection (`docs/14-protocol.md`), as a pure
  state machine: `handle/2` takes a `ProbeMessage` and returns the replies to
  send and whether to keep the stream open. `Healer.ProbeLink.Server` drives it.

  Rules:

    * The first message must be a `Hello`, with a compatible protocol version
      and valid remedy descriptors. Otherwise the healer refuses and closes.
    * A probe reports only for its own patient. A signal naming another
      patient is dropped and counted; it never reaches triage.
    * Batches larger than the advertised maximum are cut to the maximum.
    * A sender (`principal/2`: a multi-patient probe's certificate, the
      patient, or a plaintext loopback probe's patient) may send `signals_per_second` signals, with bursts up to
      `signals_burst` (config `:probe_link`), across all its sessions; a new
      or reconnected stream doesn't get a fresh burst. Signals past that are
      rejected in the `BatchAck` and never stored.
    * A sender has at most `max_sessions_per_sender` sessions open, for all
      its patients together (default 1000); a Hello past that is refused. A
      single-patient certificate (`patient:` sender), whose replicas each
      need one, has at most `max_sessions_per_patient` (default 128).
    * A Hello is bounded before anything in it is parsed or kept: at most
      #{64} remedies of at most #{16_384} bytes each, at most #{64} queries
      and #{64} vitals, names (patient, probe kind and version, queries) of
      at most #{255} bytes, a protocol version of at most #{16} bytes, and
      #{65_536} bytes in all (unknown fields included). A larger one is
      refused (`hello_too_large`). What the session keeps is copied out of
      the message, so it never holds the message itself.
    * What a sender's Hellos keep, across all its sessions, is bounded too:
      at most `max_hello_bytes_per_sender` bytes (default 16 MiB); a Hello
      past that is refused (`hello_budget_exceeded`). The descriptors are kept
      once, in `Healer.SessionRegistry`; the session keeps only the names.
    * The Hello carries a 16-byte `probe_nonce`, fresh for each connection.
      The session id is its lowercase hex, a ".", and 16 random bytes in hex,
      so a session id, and every step signed for it, belongs to this one
      connection: the probe checks the prefix before it trusts the Welcome.
    * A signal that fails in triage is counted as rejected; the rest of the
      batch and the session carry on.
    * A batch with a `batch_id` is acknowledged (`BatchAck`) once every signal
      in it is stored or rejected for good. Triage stores before it returns,
      so an ack means the signals are in the database. If a signal failed for
      a reason that may pass (its incident was unavailable), the ack asks the
      probe to retry; redelivered signals are ignored by signal id.
    * Every message after the Hello, of any type, takes a token from the
      sender's message bucket (`messages_per_second`, bursts up to
      `messages_burst`, config `:probe_link`), shared by all its sessions
      like the signal bucket. A message past it is dropped unanswered; a
      session that keeps sending past it (an overdraft of more than a burst,
      counted for the sender, across its sessions) is refused
      (`too_many_messages`) and closed.
    * A treatment step's result goes to the treatment's executor, and a
      query's answer to the caller waiting for it, only when they are for
      this session's patient; at most one result for each step of a
      treatment and only the first answer to a query go on, each rebuilt
      from its known fields (strings copied, a result's detail and undo_ref
      capped at #{1024} and #{256} bytes), so the receiver's mailbox never
      holds a decoded message whose elements went back to the decode budget
      (`Healer.ProbeLink.Codec`).
    * A result sent again after a reconnect (1.4) names the session its step
      arrived on; it is handed on as `:redelivered_result` with this
      session's id and sender, and the executor decides. A probe whose Hello
      says 1.4 or later gets a `ResultAck` for every result, wanted or not.
    * The warnings a sender's sessions write are rate limited together
      (`log_lines_per_second`, bursts of `log_lines_burst`); the rest are
      counted and dropped.

  With mTLS the probe's certificate decides which patient(s) it may report
  for (`Healer.ProbeLink.Identity`); a Hello naming any other patient is
  refused. Without TLS (loopback only) the Hello is trusted.
  """

  require Logger

  alias Healer.Copy
  alias Healer.Healing
  alias Healer.Ingest.Throttle
  alias Healer.LogText
  alias Healer.ProbeLink.Codec
  alias Healer.ProbeLink.Identity
  alias HealProtocol.Convert
  alias Heals.V1

  # Bounds on what is handed on to another process (`result/1`, `answer/1`):
  # string caps in bytes, distinct steps of one treatment handed on (a
  # treatment has at most 8 steps and as many rollback steps), query ids
  # remembered.
  @detail_bytes 1024
  @ref_bytes 256
  @error_bytes 1024
  @steps_kept 32
  # A session id is 32 hex, a ".", and 32 hex.
  @session_bytes 65
  # Treatment ids are UUIDs; an ack echoes at most this much of one.
  @id_bytes 64
  @answers_kept 16

  defstruct state: :awaiting_hello,
            stream: nil,
            identity: :none,
            principal: nil,
            session_id: nil,
            patient: nil,
            probe_kind: nil,
            remedies: [],
            accepted: 0,
            rejected: 0,
            reported_dropped: 0,
            rate_limited: 0,
            # Messages dropped unasked (Codec's hold) not yet charged to the
            # sender's overdraft.
            held_drops: 0,
            messages_dropped: 0,
            logs_dropped: 0,
            # What was handed on (`hand_on/3`): the treatment results'
            # {treatment_id, step indices}, the query answers' ids.
            results: {nil, MapSet.new()},
            answers: [],
            # The probe speaks 1.4+: its results are acknowledged (ResultAck).
            result_acks: false

  @type t :: %__MODULE__{}
  @type result :: {:cont, [V1.HealerMessage.t()], t()} | {:halt, [V1.HealerMessage.t()], t()}

  @doc """
  A new session. `stream` is the gRPC stream, used to push queries
  (`Healer.Introspect`); `identity` comes from the probe's certificate.
  """
  @spec new(term(), Identity.t()) :: t()
  def new(stream \\ nil, identity \\ :none), do: %__MODULE__{stream: stream, identity: identity}

  @spec handle(V1.ProbeMessage.t(), t()) :: result()
  def handle(%V1.ProbeMessage{} = message, s) do
    case pace(s) do
      {:ok, s} ->
        dispatch(message, s)

      {:drop, s} ->
        {:cont, [], dropped(s)}

      {:close, s} ->
        s = warn(s, fn -> "kept sending over the message rate, session closed" end)

        refuse(
          s,
          "too_many_messages",
          "a sender may send #{elem(message_rate(), 0)} messages a second"
        )
    end
  end

  defp dispatch(%V1.ProbeMessage{body: {:hello, hello}}, %{state: :awaiting_hello} = s),
    do: hello(hello, s)

  defp dispatch(%V1.ProbeMessage{}, %{state: :awaiting_hello} = s),
    do: refuse(s, "expected_hello", "the first message must be Hello")

  defp dispatch(%V1.ProbeMessage{body: {:hello, _}}, s),
    do: refuse(s, "duplicate_hello", "Hello was already received")

  # Signals over the rate are rejected, and the ack asks the probe to send
  # the batch again later (the ones stored now are then ignored by id): a
  # moment's flood, of its own or of another patient of the same
  # multi-patient probe, doesn't lose them for good.
  defp dispatch(%V1.ProbeMessage{body: {:signals, batch}}, %{state: :ready} = s) do
    {batch, over, s} = admit(batch, s)
    {s, tally} = signals(batch, s)
    s = %{s | rejected: s.rejected + over}
    tally = %{tally | rejected: tally.rejected + over, retry: tally.retry or over > 0}
    {:cont, ack(batch.batch_id, tally), s}
  end

  defp dispatch(%V1.ProbeMessage{body: {:heartbeat, _}}, s),
    do:
      {:cont, [reply({:heartbeat, %V1.Heartbeat{at: Convert.timestamp(DateTime.utc_now())}})], s}

  # The answer to a query the healer asked: handed to the waiting caller,
  # once (the first answer to each query), as a fresh struct
  # (`answer/1`). Answers to unknown or finished queries are dropped.
  defp dispatch(%V1.ProbeMessage{body: {:query_result, r}}, s) do
    case Registry.lookup(Healer.QueryRegistry, r.query_id) do
      [{caller, patient}] when patient == s.patient ->
        if r.query_id in s.answers do
          {:cont, [], s}
        else
          id = :binary.copy(r.query_id)
          send(caller, {:query_result, id, answer(r)})
          {:cont, [], %{s | answers: Enum.take([id | s.answers], @answers_kept)}}
        end

      _ ->
        {:cont, [], s}
    end
  end

  # A treatment step's result: handed to the executor driving that treatment,
  # only if it is for this probe's patient, and with this session's id: the
  # executor takes it only from the session the treatment is bound to. At
  # most one result for each step of a treatment is handed on, as a fresh
  # struct (`result/1`).
  #
  # A result sent again after a reconnect (1.4) names the session its step
  # arrived on, not this one: it goes on as `:redelivered_result`, with this
  # session's id and sender, and the executor takes it only if that names
  # its bound session and the sender is the same. A 1.4 probe gets a
  # ResultAck for every result, wanted or not, so it stops keeping it.
  defp dispatch(%V1.ProbeMessage{body: {:treatment_result, r}}, s) do
    s =
      case Registry.lookup(Healer.TreatmentRegistry, r.treatment_id) do
        [{executor, patient}] when patient == s.patient ->
          case step(s.results, r) do
            {:new, results} ->
              send(executor, hand_on(r, s))
              %{s | results: results}

            :seen ->
              s
          end

        # No executor: the healer may have restarted mid-treatment, which
        # left it interrupted. A result sent again for it (1.4) is recorded,
        # never acted on (Healer.Healing.result_after_restart/3).
        [] when r.session_id != "" ->
          case step(s.results, r) do
            {:new, results} ->
              Healing.result_after_restart(result(r), s.patient, s.principal)
              %{s | results: results}

            :seen ->
              s
          end

        _ ->
          s
      end

    {:cont, result_ack(r, s), s}
  end

  defp dispatch(%V1.ProbeMessage{}, s), do: {:cont, [], s}

  # Takes a token from the sender's message bucket, shared by all its
  # sessions in Throttle like the signal bucket, so more sessions don't mean
  # more messages. Past it the message is dropped and counted against this
  # session's own overdraft, which drains at the sender's rate; an overdraft
  # of more than a burst means this session keeps sending past the rate, and
  # it is closed. The Hello isn't counted: before it there is no sender, and
  # any other first message closes the stream anyway.
  #
  # On a real stream the codec took the token before decoding the message
  # (Healer.ProbeLink.Codec.paced/0), and one past the rate was never decoded.
  defp pace(%{state: :awaiting_hello} = s), do: {:ok, s}

  #
  # A message over the rate is charged to the sender's overdraft, a bucket
  # of the same rate and burst shared by all its sessions (like the message
  # bucket): a session is closed once that is empty, so opening more
  # sessions buys no more over-rate messages. Messages the codec dropped
  # without asking the message bucket (`:held`) are charged with the next
  # one it asks about, so a flood costs the shared Throttle about one call
  # per stream per hold.
  defp pace(s) do
    verdict =
      case Codec.paced() do
        nil -> if take_message(s.principal), do: :ok, else: :over
        verdict -> verdict
      end

    case verdict do
      :ok ->
        {:ok, s}

      :held ->
        {:drop, %{s | held_drops: s.held_drops + 1, messages_dropped: s.messages_dropped + 1}}

      :over ->
        {rate, burst} = message_rate()
        owed = s.held_drops + 1
        left = Throttle.take({:probe_overdraft, s.principal}, owed, rate, burst)
        s = %{s | held_drops: 0, messages_dropped: s.messages_dropped + 1}
        if left < owed, do: {:close, s}, else: {:drop, s}
    end
  end

  # Logged at the 1st, 10th, 100th... drop: a flood costs no log budget
  # (nor a call to Throttle) per message.
  defp dropped(%{messages_dropped: n} = s) do
    if Integer.digits(n) |> tl() |> Enum.all?(&(&1 == 0)),
      do: warn(s, fn -> "over the message rate, #{n} messages dropped" end),
      else: s
  end

  @doc false
  # Takes a token from the sender's message bucket (Healer.ProbeLink.Codec
  # calls it before decoding).
  @spec take_message(String.t()) :: boolean()
  def take_message(principal) do
    {rate, burst} = message_rate()
    Throttle.take({:probe_messages, principal}, 1, rate, burst) == 1
  end

  defp message_rate do
    cfg = Application.fetch_env!(:healer, :probe_link)
    {Keyword.get(cfg, :messages_per_second, 200), Keyword.get(cfg, :messages_burst, 2000)}
  end

  # A warning about this session, within its sender's log budget (shared by
  # all the sender's sessions); past it the line is counted and dropped, and
  # the next one that is written says how many were.
  defp warn(s, text) do
    cfg = Application.fetch_env!(:healer, :probe_link)
    rate = Keyword.get(cfg, :log_lines_per_second, 1)
    burst = Keyword.get(cfg, :log_lines_burst, 10)
    # Before hello there is no principal: a per-stream key, in the class of
    # keys anyone can make.
    {key, class} =
      if s.principal,
        do: {{:probe_log, s.principal}, :principal},
        else: {{:probe_log, {:stream, self()}}, :open}

    if Throttle.take(key, 1, rate, burst, class) == 1 do
      dropped =
        if s.logs_dropped > 0, do: " (#{s.logs_dropped} earlier warnings dropped)", else: ""

      Logger.warning("probe #{LogText.quoted(s.patient)}: #{text.()}#{dropped}")
      %{s | logs_dropped: 0}
    else
      %{s | logs_dropped: s.logs_dropped + 1}
    end
  end

  # Results and answers are handed to another process, whose mailbox may
  # hold them for a while (an executor blocked on a send to this probe): a
  # message's elements go back to the sender's decode budget once it is
  # handled (`Healer.ProbeLink.Codec`), so what is handed on must be small
  # and its own, not the decoded message. Only the known fields, strings
  # capped and copied, no unknown fields.

  # Whether `r` is the first result for its step. Only the latest
  # treatment's steps are remembered: a patient has one treatment at a time.
  defp step({id, steps}, %V1.TreatmentResult{treatment_id: id, step_index: i}) do
    cond do
      MapSet.member?(steps, i) -> :seen
      MapSet.size(steps) >= @steps_kept -> :seen
      true -> {:new, {id, MapSet.put(steps, i)}}
    end
  end

  defp step(_results, %V1.TreatmentResult{treatment_id: id, step_index: i}),
    do: {:new, {:binary.copy(id), MapSet.new([i])}}

  defp hand_on(%V1.TreatmentResult{session_id: sid} = r, s) do
    if sid == "" or sid == s.session_id,
      do: {:treatment_result, s.session_id, result(r)},
      else: {:redelivered_result, s.session_id, s.principal, result(r)}
  end

  defp result_ack(_r, %{result_acks: false}), do: []

  defp result_ack(r, _s),
    do: [
      reply(
        {:result_ack,
         %V1.ResultAck{treatment_id: capped(r.treatment_id, @id_bytes), step_index: r.step_index}}
      )
    ]

  defp result(%V1.TreatmentResult{} = r) do
    %V1.TreatmentResult{
      session_id: capped(r.session_id, @session_bytes),
      treatment_id: :binary.copy(r.treatment_id),
      step_index: r.step_index,
      outcome: r.outcome,
      reject_reason: r.reject_reason,
      detail: capped(r.detail, @detail_bytes),
      undo_ref: capped(r.undo_ref, @ref_bytes),
      duration_ms: r.duration_ms,
      # Evidence a read-only remedy captured: rebuilt and copied, bounded
      # by the message's own size here and by the executor when it is kept
      # (Healer.Healing.Evidence).
      evidence: plain(r.evidence)
    }
  end

  # The query's answer is what the caller asked for: kept whole, but rebuilt
  # without unknown fields, its strings copied.
  defp answer(%V1.QueryResult{} = r) do
    %V1.QueryResult{
      query_id: :binary.copy(r.query_id),
      ok: r.ok,
      result: plain(r.result),
      error: capped(r.error, @error_bytes)
    }
  end

  defp plain(%Google.Protobuf.Struct{fields: fields}),
    do: %Google.Protobuf.Struct{
      fields: Map.new(fields, fn {k, v} -> {:binary.copy(k), plain(v)} end)
    }

  defp plain(%Google.Protobuf.ListValue{values: values}),
    do: %Google.Protobuf.ListValue{values: Enum.map(values, &plain/1)}

  defp plain(%Google.Protobuf.Value{kind: {:struct_value, v}}),
    do: %Google.Protobuf.Value{kind: {:struct_value, plain(v)}}

  defp plain(%Google.Protobuf.Value{kind: {:list_value, v}}),
    do: %Google.Protobuf.Value{kind: {:list_value, plain(v)}}

  defp plain(%Google.Protobuf.Value{kind: {:string_value, v}}),
    do: %Google.Protobuf.Value{kind: {:string_value, :binary.copy(v)}}

  defp plain(%Google.Protobuf.Value{kind: kind}), do: %Google.Protobuf.Value{kind: kind}
  defp plain(_other), do: nil

  defp capped(bin, max) when is_binary(bin), do: bin |> LogText.cap(max) |> :binary.copy()
  defp capped(_other, _max), do: ""

  @doc "Ends the session: unregisters the probe."
  @spec close(t()) :: :ok
  def close(%{patient: nil}), do: :ok
  def close(%{patient: patient}), do: Registry.unregister(Healer.SessionRegistry, patient)

  # The bounds come first, before anything in the Hello is parsed or split:
  # a 2 MiB protocol_version must cost no more than a byte_size/1. What is
  # kept is then copied out of the message (Healer.Copy), so the session
  # holds its own few bytes, not the whole message they were sliced from.
  defp hello(h, s) do
    with {:ok, bytes} <- bounded(h),
         h = kept(h),
         :ok <-
           check(
             HealProtocol.serves?(h.protocol_version),
             "unsupported_protocol_version",
             "healer speaks #{HealProtocol.version()} and serves 1.3 and later (steps bound to a session), probe sent #{inspect(h.protocol_version)}"
           ),
         :ok <- check(h.patient != "", "missing_patient", "Hello must name the patient"),
         :ok <-
           check(
             byte_size(h.probe_nonce) == 16,
             "missing_probe_nonce",
             "Hello must carry a 16-byte probe_nonce, fresh for each connection"
           ),
         :ok <-
           check(
             Identity.allows?(s.identity, h.patient),
             "not_authorized",
             "this probe's certificate does not allow patient #{inspect(h.patient)}"
           ),
         principal = principal(s.identity, h.patient),
         {:ok, remedies} <- remedies(h.remedies),
         remedies = Copy.deep(remedies),
         id = session_id(h.probe_nonce),
         :ok <- register(h, s, principal, remedies, id, bytes) do
      cfg = Application.fetch_env!(:healer, :triage)

      welcome = %V1.Welcome{
        session_id: id,
        server_time: Convert.timestamp(DateTime.utc_now()),
        max_batch_size: batch_size(cfg[:max_batch_size], principal),
        heartbeat_seconds: cfg[:heartbeat_seconds],
        protocol_version: HealProtocol.version()
      }

      {:cont, [reply({:welcome, welcome})],
       %{
         s
         | state: :ready,
           principal: principal,
           session_id: id,
           patient: h.patient,
           probe_kind: h.probe_kind,
           remedies: Enum.map(remedies, & &1.name),
           result_acks: HealProtocol.at_least?(h.protocol_version, {1, 4})
       }}
    else
      {:refuse, reason, detail} -> refuse(s, reason, detail)
    end
  end

  @doc """
  Who sends this session's signals, for triage's per-sender cap, and which
  runbooks the session may carry and trigger (`Healer.Healing.Runbooks`): a
  multi-patient probe is one sender (`probe:<id>`) whatever patients it names;
  a single-patient probe is its patient (`patient:<name>`). A probe without
  TLS (plaintext loopback, development only) proves nothing, and is
  `loopback:<name>` for the patient its Hello names.
  """
  @spec principal(Identity.t(), String.t()) :: String.t()
  def principal({:probe, id}, _patient), do: "probe:" <> id
  def principal({:patient, p}, _patient), do: "patient:" <> p
  def principal(_identity, patient), do: "loopback:" <> patient

  # Registers the session, within the sender's session cap and Hello byte
  # budget. Register first, then count, and take it back if over: a check
  # before registering would let concurrent Hellos all see room and all
  # register. This way the last of any over-cap group to register always sees
  # the whole group, so the caps hold; at worst a racing Hello is refused when
  # there was room, and retries.
  defp register(h, s, principal, remedies, id, bytes) do
    {:ok, _} =
      Registry.register(Healer.SessionRegistry, h.patient, %{
        session_id: id,
        principal: principal,
        probe_kind: h.probe_kind,
        probe_version: h.probe_version,
        remedies: Enum.map(remedies, & &1.name),
        descriptors: remedies,
        queries: h.queries,
        stream: s.stream,
        hello_bytes: bytes,
        connected_at: DateTime.utc_now()
      })

    {count, held} = held(principal)
    max_sessions = max_sessions(principal)

    cond do
      count > max_sessions ->
        unregister(h.patient, id)
        {:refuse, "too_many_sessions", "this probe already has #{max_sessions} sessions open"}

      held > max_hello_bytes() ->
        unregister(h.patient, id)

        {:refuse, "hello_budget_exceeded",
         "this probe's sessions already hold #{max_hello_bytes()} bytes of Hello data"}

      true ->
        :ok
    end
  end

  defp unregister(patient, id),
    do: Registry.unregister_match(Healer.SessionRegistry, patient, %{session_id: id})

  # Sessions this sender has, for any patient (replicas each have one), and
  # the Hello bytes they hold.
  defp held(principal) do
    Healer.SessionRegistry
    |> Registry.select([
      {{:_, :_, :"$1"}, [{:==, {:map_get, :principal, :"$1"}, principal}],
       [{:map_get, :hello_bytes, :"$1"}]}
    ])
    |> Enum.reduce({0, 0}, fn bytes, {n, sum} -> {n + 1, sum + bytes} end)
  end

  # A single-patient certificate needs one session per replica; only a
  # multi-patient probe needs one per patient.
  defp max_sessions("patient:" <> _),
    do: Keyword.get(Application.fetch_env!(:healer, :probe_link), :max_sessions_per_patient, 128)

  defp max_sessions(_principal),
    do: Keyword.get(Application.fetch_env!(:healer, :probe_link), :max_sessions_per_sender, 1000)

  defp max_hello_bytes,
    do:
      Keyword.get(
        Application.fetch_env!(:healer, :probe_link),
        :max_hello_bytes_per_sender,
        16 * 1024 * 1024
      )

  @max_remedies 64
  @max_remedy_bytes 16_384
  @max_queries 64
  @max_name 255
  @max_version 16
  @max_hello_bytes 65_536

  # What a Hello may make the healer keep for the session's lifetime: within
  # the bounds, its size (remedies and names), else a refusal. The whole
  # Hello (protocol version, vitals, fields this healer doesn't know) is
  # bounded too, so nothing in it is ever larger than the healer will look
  # at; the counts are checked before any list is walked.
  defp bounded(h) do
    names = [h.patient, h.probe_kind, h.probe_version | h.queries]

    total =
      if counts_ok?(h) do
        sizes = Enum.map(h.remedies, &byte_size(V1.RemedyDescriptor.encode(&1)))
        kept = Enum.sum(sizes) + Enum.sum(Enum.map(names, &byte_size/1))

        if byte_size(h.protocol_version) <= @max_version and
             Enum.all?(names, &(byte_size(&1) <= @max_name)) and
             Enum.all?(sizes, &(&1 <= @max_remedy_bytes)) and
             kept + rest_bytes(h) <= @max_hello_bytes,
           do: kept
      end

    case check(
           total != nil,
           "hello_too_large",
           "a Hello may carry #{@max_remedies} remedies of #{@max_remedy_bytes} bytes, " <>
             "#{@max_queries} queries and vitals, names of #{@max_name} bytes, " <>
             "a protocol version of #{@max_version}, and #{@max_hello_bytes} bytes in all"
         ) do
      :ok -> {:ok, total}
      refusal -> refusal
    end
  end

  defp counts_ok?(h) do
    length(h.remedies) <= @max_remedies and length(h.queries) <= @max_queries and
      length(h.vitals) <= @max_queries and length(h.__unknown_fields__) <= @max_queries
  end

  # The bytes of a Hello the session doesn't keep: version, nonce, vitals
  # and unknown fields.
  defp rest_bytes(h) do
    unknown =
      Enum.reduce(h.__unknown_fields__, 0, fn
        {_n, _type, v}, sum when is_binary(v) -> sum + byte_size(v)
        _, sum -> sum + 8
      end)

    byte_size(h.protocol_version) + byte_size(h.probe_nonce) +
      Enum.sum(Enum.map(h.vitals, &byte_size/1)) + unknown
  end

  # The strings a session keeps, copied out of the message.
  defp kept(h) do
    %{
      h
      | patient: :binary.copy(h.patient),
        probe_kind: :binary.copy(h.probe_kind),
        probe_version: :binary.copy(h.probe_version),
        queries: Enum.map(h.queries, &:binary.copy/1)
    }
  end

  @doc """
  The session id for a probe nonce: its lowercase hex, ".", and 16 random
  bytes in hex. A probe accepts a Welcome only when the id starts with the hex
  of the nonce it sent.
  """
  @spec session_id(binary()) :: String.t()
  def session_id(<<_::binary-size(16)>> = nonce),
    do:
      Base.encode16(nonce, case: :lower) <>
        "." <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  # Takes as many signals as the sender's token bucket holds; the rest are
  # rejected without being looked at (counted in the ack, never stored). The
  # bucket is shared by every session of the same sender (Healer.Ingest.Throttle),
  # so opening more streams or reconnecting doesn't refill it.
  #
  # A multi-patient probe's certificate is one sender for every patient it
  # reports for, so each patient also has a bucket of its own below the
  # shared one (`patient_signals_per_second`, `patient_signals_burst`): one
  # patient's pods can't take the whole of it from the others.
  defp admit(%V1.SignalBatch{signals: wire} = batch, s) do
    cfg = Application.fetch_env!(:healer, :probe_link)
    rate = Keyword.get(cfg, :signals_per_second, 200)
    burst = Keyword.get(cfg, :signals_burst, 1000)
    n = length(wire)

    got =
      case patient_share(n, s, cfg) do
        0 -> 0
        m -> Throttle.take({:probe_signals, s.principal}, m, rate, burst)
      end

    if got == n do
      {batch, 0, s}
    else
      {kept, over} = Enum.split(wire, got)
      s = warn(s, fn -> "over the signal rate, #{length(over)} signals rejected" end)
      {%{batch | signals: kept}, length(over), %{s | rate_limited: s.rate_limited + length(over)}}
    end
  end

  # The batch size the Welcome announces: at most the bursts admit/2 takes
  # it from. A probe resends a batch whole while part of it is over the
  # rate, so a batch past a burst would never be taken past it.
  defp batch_size(size, principal) do
    cfg = Application.fetch_env!(:healer, :probe_link)
    burst = Keyword.get(cfg, :signals_burst, 1000)

    burst =
      case principal do
        "probe:" <> _ -> min(burst, Keyword.get(cfg, :patient_signals_burst, 250))
        _ -> burst
      end

    max(min(size, trunc(burst)), 1)
  end

  defp patient_share(0, _s, _cfg), do: 0

  defp patient_share(n, %{principal: "probe:" <> _} = s, cfg) do
    rate = Keyword.get(cfg, :patient_signals_per_second, 50)
    burst = Keyword.get(cfg, :patient_signals_burst, 250)
    Throttle.take({:probe_signals, s.principal, s.patient}, n, rate, burst)
  end

  defp patient_share(n, _s, _cfg), do: n

  defp remedies(wire) do
    Enum.reduce_while(wire, {:ok, []}, fn d, {:ok, acc} ->
      case Convert.descriptor_from_wire(d) do
        {:ok, desc} -> {:cont, {:ok, [desc | acc]}}
        {:error, reason} -> {:halt, {:refuse, "invalid_remedy", inspect(reason)}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      other -> other
    end
  end

  defp signals(%V1.SignalBatch{signals: wire, dropped: dropped}, s) do
    max = Application.fetch_env!(:healer, :triage)[:max_batch_size]
    {kept, cut} = Enum.split(wire, max)

    s =
      if cut != [],
        do: warn(s, fn -> "batch over #{max} signals, #{length(cut)} ignored" end),
        else: s

    s =
      if dropped > 0,
        do: warn(s, fn -> "dropped #{dropped} signals locally" end),
        else: s

    s = %{s | rejected: s.rejected + length(cut), reported_dropped: s.reported_dropped + dropped}
    tally = %{accepted: 0, rejected: length(cut), retry: false}

    Enum.reduce(kept, {s, tally}, fn w, {acc, t} ->
      with {:ok, signal} <- Convert.signal_from_wire(w),
           true <- to_string(signal.patient) == acc.patient || {:error, :foreign_patient},
           {:ok, _incident} <- safe_ingest(signal, acc.principal) do
        {%{acc | accepted: acc.accepted + 1}, %{t | accepted: t.accepted + 1}}
      else
        {:error, reason} -> rejected(acc, t, reason)
      end
    end)
  end

  defp rejected(s, tally, reason) do
    s = warn(s, fn -> "signal rejected: #{LogText.quoted(reason)}" end)

    {%{s | rejected: s.rejected + 1},
     %{tally | rejected: tally.rejected + 1, retry: tally.retry or transient?(reason)}}
  end

  # Failures that may pass: the probe should send the batch again.
  defp transient?(:incident_unavailable), do: true
  defp transient?({:triage_failed, _}), do: true
  defp transient?(_), do: false

  defp ack(0, _tally), do: []

  defp ack(batch_id, t),
    do: [
      reply(
        {:batch_ack,
         %V1.BatchAck{
           batch_id: batch_id,
           accepted: t.accepted,
           rejected: t.rejected,
           retry: t.retry
         }}
      )
    ]

  # One bad signal (a stuck or failing incident process) must never take down
  # the whole session and lose the rest of the batch.
  defp safe_ingest(signal, principal) do
    Healer.Triage.ingest(signal, principal)
  catch
    :exit, reason -> {:error, {:triage_failed, reason}}
  end

  defp check(true, _reason, _detail), do: :ok
  defp check(false, reason, detail), do: {:refuse, reason, detail}

  defp refuse(s, reason, detail),
    do: {:halt, [reply({:refusal, %V1.Refusal{reason: reason, detail: detail}})], s}

  defp reply(body), do: %V1.HealerMessage{body: body}
end
