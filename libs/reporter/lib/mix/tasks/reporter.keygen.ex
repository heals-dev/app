# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Mix.Tasks.Reporter.Keygen do
  @shortdoc "Makes the install's enrolment key and prints its DNS record"
  @moduledoc """
  Writes a new enrolment key to a file (mode 0600) and prints the TXT record to
  publish at `_heals.<domain>`.

      mix reporter.keygen path/to/heals-reporter.key
  """
  use Mix.Task

  @impl true
  def run([path]) do
    keys = Reporter.Signing.generate()

    case Reporter.Signing.write_key_file(path, keys) do
      :ok ->
        Mix.shell().info("key written to #{path} (keep it private)")
        Mix.shell().info("key id: #{Reporter.Signing.key_id(keys.public_key)}")
        Mix.shell().info("DNS TXT record at _heals.<your domain>:")
        Mix.shell().info(Reporter.Signing.txt_record(keys.public_key))

      {:error, :exists} ->
        Mix.raise("#{path} already exists; not overwriting a key")
    end
  end

  def run(_), do: Mix.raise("usage: mix reporter.keygen <key file>")
end
