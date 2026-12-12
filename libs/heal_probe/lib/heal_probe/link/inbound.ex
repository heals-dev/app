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

  Either way the response process stops with `{:shutdown, {:misbehaving_peer,
  why}}`: grpc resets the stream, and the link logs it and reconnects. What
  stays unbounded here is only what grpc holds before a message is complete:
  one message's bytes (at most grpc's `:max_message_length`, which the link
  sets to #{2} MiB unless the application set its own: grpc holds what is
  sent to the same limit, and a batch may be 1 MiB) and the frame
  that carried them.
  """
  @behaviour GRPC.Codec

  alias HealProtocol.ProtoCodec

  @max_message_bytes 64 * 1024
  @max_messages 64
  @max_bytes 1024 * 1024
  @max_elements 200_000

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
