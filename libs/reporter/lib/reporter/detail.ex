# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Detail do
  @moduledoc """
  The detail levels a sink may receive.

    * `:none`: nothing. The sink gets no record.
    * `:stack`: what happened and with what versions: the kind, the time, the
      stack, the signal, the remedy and the verdict. No recipe name and no
      free text.
    * `:full`: as `:stack`, plus the recipe and the post-mortem text, with the
      strip step applied to every text field.

    Every level passes through `Reporter.Strip` for text fields.
  """

  alias Reporter.{Record, Strip}

  @levels [:none, :stack, :full]
  @type level :: :none | :stack | :full

  @spec levels() :: [level()]
  def levels, do: @levels

  @doc "Returns the record as a sink may receive it at this level, or nil."
  @spec project(Record.t(), level()) :: Record.t() | nil
  def project(_record, :none), do: nil

  def project(%Record{} = r, :stack) do
    %{
      r
      | recipe: nil,
        postmortem: nil,
        detail: nil,
        signal: Strip.clean(r.signal),
        remedy: Strip.clean(r.remedy),
        verdict: Strip.clean(r.verdict),
        stack: Map.new(r.stack, fn {k, v} -> {Strip.clean(k), Strip.clean(v)} end)
    }
  end

  def project(%Record{} = r, :full) do
    %{
      r
      | signal: Strip.clean(r.signal),
        remedy: Strip.clean(r.remedy),
        verdict: Strip.clean(r.verdict),
        recipe: Strip.clean(r.recipe),
        postmortem: Strip.clean(r.postmortem),
        detail: Strip.clean(r.detail),
        stack: Map.new(r.stack, fn {k, v} -> {Strip.clean(k), Strip.clean(v)} end)
    }
  end

  def project(_record, level), do: raise(ArgumentError, "unknown detail level: #{inspect(level)}")
end
