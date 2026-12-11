defmodule HealProtocol.ProtoCodec do
  @moduledoc """
  The gRPC codec of the probe link: `GRPC.Codec.Proto` (content type
  `application/grpc+proto`), except that each message is checked on the wire
  with `HealProtocol.WireCheck` before it is decoded, so a peer can't make the
  decoder do quadratic work by repeating a singular message field. A message
  that fails the check raises `GRPC.RPCError` (`invalid_argument`) and is never
  decoded.

  Bounds by message type: a `ProbeMessage` may hold #{262_144} elements
  (below), a `HealerMessage` (small: a Welcome, an ack, a query or a signed
  step) #{100_000}; both nest at most #{100} levels, the decoder's own cap.
  Any other message type gets `HealProtocol.WireCheck`'s defaults.

  ## The ProbeMessage budget

  Decoding costs heap per element, not per byte: 70 bytes or more for each
  once decoded (an empty `Signal` is a struct of 11 fields; a Struct entry
  is a map key and a `Value`), and up to about 250 at the peak of decoding,
  as the heap is copied while it grows. A 2 MiB message (the healer's
  `max_message_length`) of 2-byte elements is about 1M elements, or some
  250 MB of heap for one message. So the budget is sized from what a probe
  needs to send, not from what fits in the bytes:

    * A `SignalBatch` carries at most `max_batch_size` signals (500, the
      healer's `:triage` config and its Welcome), each 4 elements of its own
      (the signal, its time, its data Struct, room for one more) plus its
      data. #{262_144} elements is about 524 a signal for a full batch: 256
      data values as Struct entries (2 elements each: the entry and its
      `Value`), half the #{512} values the healer keeps of a signal's data
      (`data_max_elements`) and more than any real probe's signals carry.
      A full batch at that cap in every signal (about 770k elements) is
      refused; the healer would keep its data, but no probe needs to send it.
    * By bytes: heal_probe sends batches of at most 1 MiB, which pass at
      any average of 4 bytes an element or more. Every leaf value costs at
      least that on the wire (a `Value` in a list: tag, length, tag, value);
      only data that is mostly empty maps and lists is denser. A full 2 MiB
      message passes at 8 bytes an element.
    * A `Hello` is at most 64 remedies, 64 queries and its vitals (the
      session refuses a larger one after decoding), well under 1000 elements
      for any real probe; a `QueryResult` is bounded by the probe's queries
      (`HealProbe.Queries`: at most 100 children of a few fields each), a few
      thousand; `TreatmentResult` and `Heartbeat` are a handful.

  At that budget one message decodes in at most #{64} MiB of heap (measured
  for the worst shapes in `HealProtocol.WireCheckTest`), and the healer
  bounds how many of a sender's messages may be decoded at once
  (`Healer.ProbeLink.Codec`), so one sender's messages can't exhaust it.
  """
  @behaviour GRPC.Codec

  alias GRPC.Codec.Proto
  alias HealProtocol.WireCheck

  @probe_elements 262_144

  @limits %{
    Heals.V1.ProbeMessage => [max_elements: @probe_elements, max_depth: 100],
    Heals.V1.HealerMessage => [max_elements: 100_000, max_depth: 100]
  }

  @impl true
  def name, do: "proto"

  @impl true
  def encode(struct, opts \\ []), do: Proto.encode(struct, opts)

  @impl true
  def decode(binary, module), do: decode(binary, module, fn _counts -> :ok end)

  @doc """
  `decode/2`, but once the message passes the wire check and before it is
  decoded, calls `admit` with what the check counted (`measure/2`). `admit`
  may raise to refuse it; whatever it returns, the message is then decoded.
  """
  @spec decode(binary(), module(), (map() -> any())) :: struct()
  def decode(binary, module, admit) when is_function(admit, 1) do
    case measure(binary, module) do
      {:ok, counts} ->
        admit.(counts)
        Protobuf.decode(binary, module)

      {:error, why} ->
        raise GRPC.RPCError, status: :invalid_argument, message: why

      :error ->
        raise GRPC.RPCError, status: :invalid_argument, message: "invalid protobuf"
    end
  end

  @doc "The most elements a message of `module` may hold."
  @spec max_elements(module()) :: pos_integer()
  def max_elements(module) do
    @limits |> Map.get(module, []) |> Keyword.get(:max_elements, WireCheck.max_elements())
  end

  @doc "The wire check `decode/2` runs for `module`."
  @spec check(binary(), module()) :: WireCheck.result()
  def check(binary, module) do
    case measure(binary, module) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  @doc "`check/2`, with the elements and items it counted."
  @spec measure(binary(), module()) ::
          {:ok, %{elements: non_neg_integer(), items: non_neg_integer()}}
          | {:error, String.t()}
          | :error
  def measure(binary, module) do
    opts = Map.get(@limits, module, [])
    WireCheck.measure(module, binary, [label: inspect(module)] ++ opts)
  end
end
