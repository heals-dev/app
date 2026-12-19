# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Record do
  @moduledoc """
  One thing a heals install saw or decided, as a sink receives it.

  `stack` holds the versions of what runs, for example
  `%{"kubernetes" => "1.37", "heals" => "0.1.6"}`. Text fields may hold
  identifiers from the install; the detail level and `Reporter.Strip` decide
  what leaves it.
  """

  @enforce_keys [:kind, :at]
  defstruct [
    :kind,
    :at,
    :signal,
    :remedy,
    :verdict,
    :recipe,
    :postmortem,
    stack: %{},
    detail: nil
  ]

  @type t :: %__MODULE__{
          kind: atom(),
          at: DateTime.t(),
          stack: %{optional(String.t()) => String.t()},
          signal: String.t() | nil,
          remedy: String.t() | nil,
          verdict: String.t() | nil,
          recipe: String.t() | nil,
          postmortem: String.t() | nil,
          detail: String.t() | nil
        }

  @doc "The record as a map of JSON-ready values, without empty fields."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = r) do
    %{
      kind: r.kind,
      at: DateTime.to_iso8601(r.at),
      stack: r.stack,
      signal: r.signal,
      remedy: r.remedy,
      verdict: r.verdict,
      recipe: r.recipe,
      postmortem: r.postmortem,
      detail: r.detail
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end
end
