defmodule HealProbe.Link.Inbound do
  @moduledoc """
  The codec of the probe link's stream, and the bound on what the healer may
  have sent that the link hasn't taken yet.

  grpc decodes each of the healer's messages in the stream's response process
  as soon as its bytes arrive, and queues it there until the link's reader
  asks for it; HTTP/2 flow control doesn't hold the healer back meanwhile (the
  receive window is refilled on arrival). So this codec, which runs in that
  process:

    * refuses a message over #{64} KiB undecoded. Nothing the healer sends
      needs more: step params are at most 4 KiB of JSON, and a signed step
      with its ML-DSA-87 signature stays well under 16 KiB; queries,
      Welcome, acks and refusals are small. The Go, Python and Rust SDKs
      have the same limit;
    * checks each message on the wire before decoding it
      (`HealProtocol.ProtoCodec`): one that repeats a singular message field,
      or is past the element or depth bounds, is never decoded;
    * charges each decoded message to the stream's backlog, and the reader
      gives it back once the link has taken the message (`release/1`). At
      most #{64} messages, #{1} MiB on the wire and #{200_000} elements may be
      waiting at once.

  Before any of that, while a message is still arriving, `watch/2` follows
  the stream's framing from its first byte (a debug hook in that process, so
  it sees each HTTP/2 DATA frame before grpc appends it to its buffer):

    * a length prefix that declares more than #{64} KiB stops the stream at
      the prefix. grpc's own receive limit is its `:max_message_length`,
      which is also its send limit (the link sets #{2} MiB, as a batch may be
      1 MiB); without this, a declared 2 MiB message sent a few bytes per
      frame would make grpc copy its growing buffer for every frame;
    * more than #{8} headers, trailers and errors (interim 1xx responses
      come as errors, and grpc queues each one) stop the stream;
    * it records since when a message has been incomplete, so the link can
      close a stream whose message stays incomplete for more than #{5} s
      (`partial_since/1`).

  Either way the response process stops with `{:shutdown, {:misbehaving_peer,
  why}}`: grpc resets the stream, and the link logs it and reconnects. What
  stays held here before a message is complete is at most one message's
  bytes (64 KiB, for at most 5 s) and the frame that carried them.
  """
  @behaviour GRPC.Codec

  alias HealProtocol.ProtoCodec

  @max_message_bytes 64 * 1024
  @max_messages 64
  @max_bytes 1024 * 1024
  @max_elements 200_000
  @framing {__MODULE__, :framing}
  @watch_timeout 5_000
  @other_events {__MODULE__, :other_events}
  @max_other_events 8

  @enforce_keys [:message, :ticket]
  defstruct [:message, :ticket]

  @typedoc "A decoded message and what it costs the backlog until it is released."
  @type t :: %__MODULE__{
          message: struct(),
          ticket: {:atomics.atomics_ref(), pos_integer(), non_neg_integer()}
        }

  @impl true
  def name, do: "proto"

  @impl true
  def encode(struct, opts \\ []), do: ProtoCodec.encode(struct, opts)

  @doc "The largest message the healer may send, in bytes."
  @spec max_message_bytes() :: pos_integer()
  def max_message_bytes, do: @max_message_bytes

  @impl true
  def decode(binary, _module) when byte_size(binary) > @max_message_bytes,
    do: exit({:shutdown, {:misbehaving_peer, :message_too_large}})

  def decode(binary, module) do
    case ProtoCodec.measure(binary, module) do
      {:ok, %{elements: elements}} ->
        ticket = charge(byte_size(binary), elements)
        %__MODULE__{message: Protobuf.decode(binary, module), ticket: ticket}

      {:error, why} ->
        exit({:shutdown, {:misbehaving_peer, why}})

      :error ->
        exit({:shutdown, {:misbehaving_peer, "invalid protobuf"}})
    end
  end

  @doc """
  Follows the framing of a stream's response process (grpc's
  `StreamResponseProcess`, `pid`) from now on: a declared length over
  #{64} KiB stops it with `{:shutdown, {:misbehaving_peer,
  :message_too_large}}`, and `partial` (from `partial_tracker/0`) records
  since when a message has been incomplete. Where the framing stands is read
  from the process's buffer, in the process, so bytes that arrived before the
  watch began are counted too, and a declared length over the limit among
  them stops the process the same way. `:error` if the process doesn't
  answer or was stopped.
  """
  @spec watch(pid() | nil, :atomics.atomics_ref()) :: :ok | :error
  def watch(pid, partial) when is_pid(pid) do
    hook = fn partial, event, _name -> on_event(partial, event) end
    :ok = :sys.install(pid, {hook, partial}, @watch_timeout)

    _ =
      :sys.replace_state(
        pid,
        fn state ->
          case framing(state) do
            {:ok, framing} ->
              Process.put(@framing, framing)
              note_partial(partial, framing)

            # A declared length already in the buffer that is too large stops
            # the process here, as on_event/2 would have (the exit to self
            # ends it before this returns, so watch/2 gets an exit).
            {:error, why} ->
              Process.exit(self(), {:shutdown, {:misbehaving_peer, why}})
          end

          state
        end,
        @watch_timeout
      )

    :ok
  catch
    :exit, _ -> :error
  end

  def watch(_no_process, _partial), do: :error

  @doc "A tracker for `watch/2`: where it records an incomplete message."
  @spec partial_tracker() :: :atomics.atomics_ref()
  def partial_tracker, do: :atomics.new(2, signed: true)

  @doc """
  Since when (monotonic milliseconds) the watched stream has had an
  incomplete message, or nil when it has none.
  """
  @spec partial_since(:atomics.atomics_ref()) :: integer() | nil
  def partial_since(partial) do
    if :atomics.get(partial, 1) == 1, do: :atomics.get(partial, 2), else: nil
  end

  # The framing where grpc's buffer leaves it: what it holds is always the
  # start of the next message (complete ones are taken out at once).
  defp framing(%{buffer: buffer}) when is_binary(buffer),
    do: scan(buffer, {:prefix, <<>>, nil}, System.monotonic_time(:millisecond))

  defp framing(_state), do: {:ok, {:prefix, <<>>, nil}}

  # Runs in the response process for each event, before grpc handles it: a
  # DATA frame moves the framing on. A frame that declares too much stops the
  # process before grpc appends it (an exit here would only remove the hook).
  defp on_event(partial, {:in, {:"$gen_call", _from, {:consume_response, {:data, data}}}})
       when is_binary(data) do
    framing = Process.get(@framing, {:prefix, <<>>, nil})

    case scan(data, framing, System.monotonic_time(:millisecond)) do
      {:ok, framing} ->
        Process.put(@framing, framing)
        note_partial(partial, framing)

      {:error, why} ->
        Process.exit(self(), {:shutdown, {:misbehaving_peer, why}})
    end

    partial
  end

  # Headers, trailers and errors: a stream has one set of headers, one of
  # trailers and maybe an error, but interim (1xx) responses each come as an
  # error that grpc queues here, with no limit of its own. Past a few the
  # process stops, before grpc queues another.
  defp on_event(partial, {:in, {:"$gen_call", _from, {:consume_response, {type, _}}}})
       when type in [:headers, :trailers, :error] do
    n = Process.get(@other_events, 0) + 1
    Process.put(@other_events, n)

    if n > @max_other_events,
      do: Process.exit(self(), {:shutdown, {:misbehaving_peer, :too_many_headers}})

    partial
  end

  defp on_event(partial, _event), do: partial

  # {:prefix, bytes of the length prefix so far, since} or {:body, bytes
  # left, since}; since is when the message's first byte came (nil between
  # messages).
  defp scan(<<>>, framing, _now), do: {:ok, framing}

  defp scan(data, {:prefix, <<>>, nil}, now), do: scan(data, {:prefix, <<>>, now}, now)

  defp scan(data, {:prefix, head, since}, now) do
    need = 5 - byte_size(head)

    case data do
      <<more::binary-size(^need), rest::binary>> ->
        <<_flag, length::32>> = head <> more

        cond do
          length > @max_message_bytes -> {:error, :message_too_large}
          length == 0 -> scan(rest, {:prefix, <<>>, nil}, now)
          true -> scan(rest, {:body, length, since}, now)
        end

      short ->
        {:ok, {:prefix, head <> short, since}}
    end
  end

  defp scan(data, {:body, left, since}, now) do
    case data do
      <<_::binary-size(^left), rest::binary>> -> scan(rest, {:prefix, <<>>, nil}, now)
      _ -> {:ok, {:body, left - byte_size(data), since}}
    end
  end

  defp note_partial(partial, {:prefix, <<>>, _since}), do: :atomics.put(partial, 1, 0)

  defp note_partial(partial, {_phase, _bytes, since}) do
    :atomics.put(partial, 2, since)
    :atomics.put(partial, 1, 1)
  end

  @doc "Gives a taken message's share of the backlog back."
  @spec release(t()) :: :ok
  def release(%__MODULE__{ticket: {backlog, bytes, elements}}) do
    :atomics.sub(backlog, 1, 1)
    :atomics.sub(backlog, 2, bytes)
    :atomics.sub(backlog, 3, elements)
    :ok
  end

  # The backlog of this stream: one per response process, made with its
  # first message.
  defp charge(bytes, elements) do
    backlog =
      case Process.get(__MODULE__) do
        nil ->
          ref = :atomics.new(3, signed: true)
          Process.put(__MODULE__, ref)
          ref

        ref ->
          ref
      end

    messages = :atomics.add_get(backlog, 1, 1)
    total_bytes = :atomics.add_get(backlog, 2, bytes)
    total_elements = :atomics.add_get(backlog, 3, elements)

    if messages > @max_messages or total_bytes > @max_bytes or total_elements > @max_elements,
      do: exit({:shutdown, {:misbehaving_peer, :inbound_backlog}})

    {backlog, bytes, elements}
  end
end
