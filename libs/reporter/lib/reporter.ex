# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter do
  @moduledoc """
  Reporting for a heals install. Records go to the enabled sinks, each at its
  own detail level. Nothing here changes what heals decides.
  """

  alias Reporter.{Config, Detail, Record}

  @doc """
  Opens every enabled sink. Returns the open sinks, each with its state, to be
  passed to `emit/2`.
  """
  @spec open([map()]) :: {:ok, [map()]} | {:error, term()}
  def open(sink_settings) do
    with {:ok, sinks} <- Config.enabled(sink_settings) do
      Enum.reduce_while(sinks, {:ok, []}, fn sink, {:ok, acc} ->
        case sink.module.init(sink.opts) do
          {:ok, state} -> {:cont, {:ok, [Map.put(sink, :state, state) | acc]}}
          {:error, reason} -> {:halt, {:error, {sink.module, reason}}}
        end
      end)
      |> case do
        {:ok, open} -> {:ok, Enum.reverse(open)}
        err -> err
      end
    end
  end

  @doc """
  Sends one record to every open sink, each at its own detail level. Returns
  the open sinks with their updated state, and the sinks that failed, with why.
  """
  @spec emit(Record.t(), [map()]) :: {[map()], [{module(), term()}]}
  def emit(%Record{} = record, sinks) do
    Enum.map_reduce(sinks, [], fn sink, failures ->
      case Detail.project(record, sink.detail) do
        nil ->
          {sink, failures}

        projected ->
          case sink.module.write(projected, sink.state) do
            {:ok, state} -> {%{sink | state: state}, failures}
            {:error, reason} -> {sink, [{sink.module, reason} | failures]}
          end
      end
    end)
    |> then(fn {sinks, failures} -> {sinks, Enum.reverse(failures)} end)
  end
end
