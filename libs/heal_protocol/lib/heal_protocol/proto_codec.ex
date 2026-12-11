defmodule HealProtocol.ProtoCodec do
  @moduledoc """
  The gRPC codec of the probe link: `GRPC.Codec.Proto` (content type
  `application/grpc+proto`), except that each message is checked on the wire
  with `HealProtocol.WireCheck` before it is decoded, so a peer can't make the
  decoder do quadratic work by repeating a singular message field. A message
  that fails the check raises `GRPC.RPCError` (`invalid_argument`) and is never
  decoded.

  Bounds by message type: a `ProbeMessage` (at most 2 MiB on the healer) may
  hold #{1_000_000} elements, which every well-formed message of that size
  stays under, and a `HealerMessage` (small: a Welcome, an ack, a query or a
  signed step) #{100_000}; both nest at most #{100} levels, the decoder's own
  cap. Any other message type gets `HealProtocol.WireCheck`'s defaults.
  """
  @behaviour GRPC.Codec

  alias GRPC.Codec.Proto
  alias HealProtocol.WireCheck

  @limits %{
    Heals.V1.ProbeMessage => [max_elements: 1_000_000, max_depth: 100],
    Heals.V1.HealerMessage => [max_elements: 100_000, max_depth: 100]
  }

  @impl true
  def name, do: "proto"

  @impl true
  def encode(struct, opts \\ []), do: Proto.encode(struct, opts)

  @impl true
  def decode(binary, module) do
    case measure(binary, module) do
      {:ok, _} ->
        Protobuf.decode(binary, module)

      {:error, why} ->
        raise GRPC.RPCError, status: :invalid_argument, message: why

      :error ->
        raise GRPC.RPCError, status: :invalid_argument, message: "invalid protobuf"
    end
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
