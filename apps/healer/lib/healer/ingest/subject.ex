defmodule Healer.Ingest.Subject do
  @moduledoc """
  The subject of a signal made from an OpenTelemetry exception: what decides,
  with patient, kind and source, which incident it joins.

  Usually that is the exception type, so one kind of failure becomes one
  incident. Some types say nothing about the failure: Go's
  `*errors.errorString` is every `errors.New`, and `*fmt.wrapError` every
  `fmt.Errorf` with `%w`; Python's `Exception`, Java's
  `java.lang.RuntimeException` and JavaScript's `Error` are much the same.
  With only the type, unrelated errors of one service would share one
  incident, and one runbook's treatment.

  For those generic types the subject is the type and the message's shape:
  the message with what varies between occurrences replaced (quoted strings,
  UUIDs, long hex runs, IP addresses, numbers, then extra whitespace), cut to
  #{120} bytes. `connection to 10.0.0.7:5432 refused after 3 tries` and the
  same with another address and count are one incident;
  `payment declined` is another. A generic type without a message stays the
  type alone.
  """

  @generic MapSet.new([
             # Go
             "*errors.errorString",
             "*fmt.wrapError",
             "*fmt.wrapErrors",
             "*errors.joinError",
             # Python
             "Exception",
             "builtins.Exception",
             "RuntimeError",
             "builtins.RuntimeError",
             # Java and JVM languages
             "java.lang.Exception",
             "java.lang.RuntimeException",
             "java.lang.Throwable",
             "java.lang.Error",
             # JavaScript / TypeScript
             "Error",
             # .NET
             "System.Exception",
             "System.ApplicationException",
             # Elixir / Erlang
             "RuntimeError",
             "ErlangError",
             # Rust (anyhow, Box<dyn Error>)
             "anyhow::Error",
             "Box<dyn Error>",
             "alloc::boxed::Box<dyn core::error::Error>"
           ])

  @shape_bytes 120

  @doc """
  The subject for an exception of `type` with `message`; `fallback` when
  there is no type (a span's name, a log's event name).
  """
  @spec of(term(), term(), term()) :: term()
  def of(type, message, fallback)

  def of(type, message, _fallback) when is_binary(type) and type != "" do
    if generic?(type) and is_binary(message) and shape(message) != "",
      do: type <> ": " <> shape(message),
      else: type
  end

  def of(_type, _message, fallback), do: fallback

  @doc "Whether an exception type says nothing about the failure."
  @spec generic?(String.t()) :: boolean()
  def generic?(type), do: MapSet.member?(@generic, type)

  @doc """
  A message's shape: what varies between occurrences replaced, so
  occurrences of one failure share it. Read only from the first #{1024} bytes.
  """
  @spec shape(String.t()) :: String.t()
  def shape(message) do
    message
    |> binary_part(0, min(byte_size(message), 1024))
    |> String.replace(~r/[^\x20-\x7e]+/u, " ")
    |> String.replace(~r/"[^"]*"|'[^']*'|`[^`]*`/, "<s>")
    |> String.replace(
      ~r/\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b/,
      "<id>"
    )
    |> String.replace(~r/\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b/, "<ip>")
    |> String.replace(~r/\b(?:0x)?[0-9a-fA-F]*\d[0-9a-fA-F]*\b/, fn hex ->
      if byte_size(hex) >= 8 and hex =~ ~r/[a-fA-F]/, do: "<hex>", else: hex
    end)
    |> String.replace(~r/\d+(?:\.\d+)?/, "<n>")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> cut()
  end

  # Cut on a byte boundary; the shape is ASCII by now.
  defp cut(s) when byte_size(s) <= @shape_bytes, do: s
  defp cut(s), do: binary_part(s, 0, @shape_bytes)
end
