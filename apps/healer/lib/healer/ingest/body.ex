defmodule Healer.Ingest.Body do
  @moduledoc """
  Reads an ingest request body: at most #{4_000_000} bytes on the wire, and,
  when it's gzip-compressed (`Content-Encoding: gzip`, common for OTLP
  exporters), at most #{4_000_000} bytes once inflated (`:http_ingest`
  `max_inflated_bytes`). Inflating stops at
  the limit, so a small compressed body can't expand into gigabytes.
  """

  import Plug.Conn

  @max_wire 4_000_000
  @max_inflated 4_000_000

  @spec read(Plug.Conn.t()) ::
          {:ok, binary(), Plug.Conn.t()} | {:error, 413 | 415 | 400, String.t(), Plug.Conn.t()}
  def read(conn, limits \\ []) do
    max_wire = Keyword.get(limits, :max_wire, @max_wire)
    max_inflated = Keyword.get(limits, :max_inflated, @max_inflated)

    case read_body(conn, length: max_wire, read_length: 1_000_000) do
      {:ok, body, conn} ->
        decode(get_req_header(conn, "content-encoding"), body, max_inflated, conn)

      {:more, _, conn} ->
        {:error, 413, "body over #{max_wire} bytes", conn}

      {:error, _} ->
        {:error, 400, "could not read the body", conn}
    end
  end

  defp decode(enc, body, _max, conn) when enc in [[], ["identity"]], do: {:ok, body, conn}

  defp decode(["gzip"], body, max, conn) do
    case gunzip(body, max) do
      {:ok, plain} -> {:ok, plain, conn}
      :too_big -> {:error, 413, "body over #{max} bytes once inflated", conn}
      :error -> {:error, 400, "invalid gzip body", conn}
    end
  end

  defp decode(_other, _body, _max, conn),
    do: {:error, 415, "content-encoding must be gzip or identity", conn}

  @doc false
  @spec gunzip(binary(), pos_integer()) :: {:ok, binary()} | :too_big | :error
  def gunzip(data, max) do
    z = :zlib.open()

    try do
      # 31: gzip header (16) + max window (15)
      :ok = :zlib.inflateInit(z, 31)
      inflate(z, :zlib.safeInflate(z, data), [], 0, max)
    catch
      :error, _ -> :error
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, {status, out}, acc, size, max) do
    size = size + :erlang.iolist_size(out)

    cond do
      size > max -> :too_big
      # inflateEnd raises if the stream stopped short (truncated input).
      status == :finished -> :zlib.inflateEnd(z) && {:ok, IO.iodata_to_binary([acc, out])}
      true -> inflate(z, :zlib.safeInflate(z, []), [acc, out], size, max)
    end
  end
end
