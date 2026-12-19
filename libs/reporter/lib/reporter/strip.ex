# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Strip do
  @moduledoc """
  The fixed strip step: what must never leave an install, whatever the sink
  and the detail level. It runs on every text field before a sink sees it.

  It removes IPv4 and IPv6 addresses, host names, and anything that looks like
  a secret (long hexadecimal or base64 runs, and `key=value` pairs whose key
  names a secret). It is deliberately strict: a false positive hides a word,
  and a false negative would leak a name.
  """

  # A full address with a scheme: its path or query may hold a token.
  @url ~r{\b[a-zA-Z][a-zA-Z0-9+.\-]*://\S+}
  @ipv4 ~r/\b(?:\d{1,3}\.){3}\d{1,3}\b/
  # Full form (eight groups), or a compressed form with "::". Plain times
  # such as 10:00:00 are not matched: they have no "::" and too few groups.
  @ipv6 ~r/\b(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}\b|\b(?:[0-9a-fA-F]{1,4}:){1,7}:(?:[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4})*)?|::[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4})*\b/
  # Dotted names, such as a host or a service's address.
  @host ~r/\b(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+(?:svc|local|internal|cluster\.local|sslip\.io|corp|lan|[a-z]{2,})\b/i
  @long_run ~r/\b[A-Za-z0-9+\/_-]{24,}={0,2}\b/
  @secret_pair ~r/\b(password|passwd|secret|token|key|credential)\s*[:=]\s*\S+/i

  @doc "Returns the text with every identifier and secret-like run replaced."
  @spec clean(String.t()) :: String.t()
  def clean(text) when is_binary(text) do
    text
    |> then(&Regex.replace(@url, &1, "<url>"))
    |> then(&Regex.replace(@secret_pair, &1, "\\1=<removed>"))
    |> then(&Regex.replace(@ipv6, &1, "<address>"))
    |> then(&Regex.replace(@ipv4, &1, "<address>"))
    |> then(&Regex.replace(@host, &1, "<host>"))
    |> then(&Regex.replace(@long_run, &1, "<removed>"))
  end

  def clean(nil), do: nil
end
