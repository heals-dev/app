# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Config do
  @moduledoc """
  Which sinks are on, and at what detail level. Reporting is off unless a sink
  is listed and enabled.

  A sink is `%{module: Reporter.Sink.JSONL, enabled: true, detail: :stack, opts: %{path: "..."}}`.
  """

  alias Reporter.Detail

  @type sink :: %{module: module(), enabled: boolean(), detail: Detail.level(), opts: map()}

  @doc "Checks a list of sink settings and returns the enabled ones, or an error."
  @spec enabled([map()]) :: {:ok, [sink()]} | {:error, term()}
  def enabled(sinks) when is_list(sinks) do
    Enum.reduce_while(sinks, {:ok, []}, fn spec, {:ok, acc} ->
      case check(spec) do
        {:ok, %{enabled: true} = sink} -> {:cont, {:ok, [sink | acc]}}
        {:ok, _off} -> {:cont, {:ok, acc}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp check(%{module: module} = spec) when is_atom(module) do
    detail = Map.get(spec, :detail, :none)
    enabled = Map.get(spec, :enabled, false)

    cond do
      detail not in Detail.levels() ->
        {:error, {:unknown_detail, detail}}

      not is_boolean(enabled) ->
        {:error, {:enabled_not_boolean, enabled}}

      true ->
        {:ok,
         %{module: module, enabled: enabled, detail: detail, opts: Map.get(spec, :opts, %{})}}
    end
  end

  defp check(spec), do: {:error, {:missing_module, spec}}
end
