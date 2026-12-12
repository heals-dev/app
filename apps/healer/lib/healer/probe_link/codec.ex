defmodule Healer.ProbeLink.Codec do
  @moduledoc """
  The probe link's codec: `HealProtocol.ProtoCodec` (the wire check, then
  the decode), within a budget for each sender of what it may have decoded
  at once.

  One message is at most #{262_144} elements, which decode in at most
  64 MiB of heap (`HealProtocol.ProtoCodec`). A sender may hold many streams
  (`max_pending_per_peer` waiting for a Hello, `max_sessions_per_sender`
  after), and each could be decoding a message of its own; the per-sender
  limits on messages and signals (`Healer.ProbeLink.Session`) apply only to
  a message already decoded. So before a message is decoded, the elements
  the wire check counted are taken from the sender's budget,
  `max_decode_elements_per_sender` (config `:probe_link`, default
  #{524_288}: two messages at their cap), and given back once the session
  has handled it (`release/0`). A message past the budget isn't decoded: its
  stream ends (`resource_exhausted`), and the probe reconnects and sends it
  again. So one sender's decoded messages hold at most about 128 MiB of
  heap at a time, whatever it sends and on however many streams.

  A message still arriving is not charged here: its bytes are bounded by
  grpc's `max_message_length` (1.25 MiB), by the streams a sender may hold
  (`max_pending_per_peer`, and `max_sessions_per_patient` or
  `max_sessions_per_sender`), in time by `message_timeout_ms`, and in
  number by `max_incomplete_per_peer`: a stream whose message's length
  prefix arrives while its peer already has that many messages arriving is
  refused (`Healer.ProbeLink.Framing`).

  Once the stream's Hello is accepted (`pace/1`), each message also takes
  its token from the sender's message bucket (`messages_per_second`,
  `Healer.ProbeLink.Session`) before it is decoded: a message past the rate
  is not decoded at all, and the session sees an empty message and the
  verdict (`paced/0`), and drops it or closes the stream. After one, the
  stream's messages for the next #{100} ms are dropped the same way without
  asking the bucket.

  The sender is the stream's peer (`Healer.ProbeLink.Server`): its
  certificate's identity under TLS, else its address. A stream's process
  decodes its own messages, one at a time, so it holds one entry in
  `Healer.DecodeRegistry` at most; the entry goes with the process.
  """
  @behaviour GRPC.Codec

  alias Healer.ProbeLink.Session
  alias HealProtocol.ProtoCodec

  @peer {__MODULE__, :peer}
  @taken {__MODULE__, :taken}
  @principal {__MODULE__, :principal}
  @paced {__MODULE__, :paced}
  @hold {__MODULE__, :hold}
  @hold_ms 100
  # A message this large is garbage collected away once handled, before its
  # elements go back to the budget, so the budget counts heap that is held.
  @collect_over 10_000

  @impl true
  def name, do: "proto"

  @impl true
  def encode(struct, opts \\ []), do: ProtoCodec.encode(struct, opts)

  @impl true
  def decode(binary, module) do
    case Process.get(@principal) do
      nil ->
        ProtoCodec.decode(binary, module, &take/1)

      principal ->
        cond do
          holding?() ->
            Process.put(@paced, :held)
            struct(module)

          Session.take_message(principal) ->
            Process.put(@paced, :ok)
            ProtoCodec.decode(binary, module, &take/1)

          true ->
            Process.put(@hold, System.monotonic_time(:millisecond) + @hold_ms)
            Process.put(@paced, :over)
            struct(module)
        end
    end
  end

  # After a message over the rate, this stream's next messages for
  # @hold_ms are dropped without asking the shared bucket: a sender over its
  # rate on many streams can't turn every message into a call to Throttle.
  defp holding? do
    case Process.get(@hold) do
      nil ->
        false

      until ->
        if System.monotonic_time(:millisecond) < until,
          do: true,
          else: Process.delete(@hold) && false
    end
  end

  @doc """
  From now on, this process's messages take their token from `principal`'s
  message bucket before they are decoded.
  """
  @spec pace(String.t()) :: :ok
  def pace(principal) do
    Process.put(@principal, principal)
    :ok
  end

  @doc """
  Whether the last message decoded here took its token (`:ok`), was over the
  rate and was not decoded (`:over`), was dropped undecoded without asking
  the bucket because the stream was over the rate a moment ago (`:held`), or
  was not paced here (`nil`). Read once.
  """
  @spec paced() :: :ok | :over | :held | nil
  def paced, do: Process.delete(@paced)

  @doc "Charges this process's decodes to `peer`'s budget from now on."
  @spec bind(term()) :: :ok
  def bind(peer) do
    Process.put(@peer, peer)
    :ok
  end

  @doc """
  Gives back what the last decode took from the sender's budget, once the
  message it decoded is handled.
  """
  @spec release() :: :ok
  def release do
    case Process.delete(@taken) do
      nil ->
        :ok

      elements ->
        if elements > @collect_over, do: :erlang.garbage_collect()
        Registry.unregister(Healer.DecodeRegistry, Process.get(@peer))
    end
  end

  @doc "What `peer`'s streams have taken from its budget now."
  @spec held(term()) :: non_neg_integer()
  def held(peer) do
    Healer.DecodeRegistry
    |> Registry.lookup(peer)
    |> Enum.reduce(0, fn {_pid, n}, sum -> sum + n end)
  end

  # Takes the message's elements from the sender's budget, or refuses it.
  # Register first, then count, and take it back if over: concurrent decodes
  # can't all see room.
  defp take(%{elements: elements}) do
    case Process.get(@peer) do
      nil ->
        :ok

      peer ->
        release()
        {:ok, _} = Registry.register(Healer.DecodeRegistry, peer, elements)
        Process.put(@taken, elements)

        if held(peer) > budget() do
          release()

          raise GRPC.RPCError,
            status: :resource_exhausted,
            message: "this probe's streams are decoding more than #{budget()} elements at once"
        end
    end
  end

  defp budget do
    :healer
    |> Application.fetch_env!(:probe_link)
    |> Keyword.get(:max_decode_elements_per_sender, 524_288)
  end
end
