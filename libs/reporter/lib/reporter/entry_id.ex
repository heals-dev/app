# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.EntryId do
  @moduledoc """
  A stable identifier for a record: the same record always gets the same id,
  so a feed item or an entry file is never written twice under two names.
  """

  alias Reporter.Record

  @doc "Returns an id such as `HEALS-3F9AC1D0E8B7`."
  @spec for_record(Record.t()) :: String.t()
  def for_record(%Record{kind: kind, at: at, signal: signal}) do
    digest =
      :crypto.hash(
        :sha256,
        Enum.join([to_string(kind), DateTime.to_iso8601(at), signal || ""], "|")
      )

    "HEALS-" <> (digest |> Base.encode16() |> binary_part(0, 12))
  end
end
