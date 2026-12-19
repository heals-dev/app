# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Sink do
  @moduledoc """
  A sink: one kind of output. Every sink is switched on or off and given a
  detail level by its configuration (see `Reporter.Config`).

  A sink receives only records already projected to its detail level.
  """

  @callback init(opts :: map()) :: {:ok, state :: term()} | {:error, term()}
  @callback write(Reporter.Record.t(), state :: term()) :: {:ok, term()} | {:error, term()}
end
