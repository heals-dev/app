defmodule Healer.RuntimeConfig do
  @moduledoc """
  Parses the environment settings `config/runtime.exs` reads where a wrong
  value must stop the healer rather than fail open, and where an error must
  never print a secret.
  """

  alias Healer.HTTP.Forwarded

  @doc """
  `HEALS_APPROVALS_TRUSTED_PROXIES`, `HEALS_INGEST_TRUSTED_PROXIES`: CIDRs
  separated by commas (`Healer.HTTP.Forwarded`). An entry that is no CIDR
  stops the healer: a typo must not trust the wrong address, or silently
  none.
  """
  @spec trusted_proxies(String.t(), String.t()) :: [String.t()]
  def trusted_proxies(value, name) do
    list = value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    if Enum.all?(list, &(Forwarded.cidr(&1) != :error)),
      do: list,
      else: raise(ArgumentError, "#{name} must be CIDRs separated by commas")
  end

  @doc """
  `HEALS_KILL_SWITCH`: `1` or `true` is on; `0`, `false` or empty is off.
  Anything else stops the healer (a typo must not leave the switch off).
  """
  @spec kill_switch(String.t()) :: boolean()
  def kill_switch(value) do
    case value |> String.trim() |> String.downcase() do
      v when v in ["1", "true"] -> true
      v when v in ["0", "false", ""] -> false
      _ -> raise ArgumentError, "HEALS_KILL_SWITCH must be 1, true, 0, false or empty"
    end
  end

  @doc """
  `HEALS_INTENT_LOG_ANCHOR`: a head of the intent log kept outside the
  database, `<seq>:<hash>` as the healer logs it (`intent log head seq=...
  hash=...`, the hash in hex). Anything else stops the healer.
  """
  @spec intent_log_anchor(String.t()) :: %{seq: pos_integer(), hash: binary()}
  def intent_log_anchor(value) do
    with [seq, hex] <- value |> String.trim() |> String.split(":"),
         {seq, ""} when seq > 0 <- Integer.parse(seq),
         {:ok, hash} when byte_size(hash) == 48 <- Base.decode16(hex, case: :mixed) do
      %{seq: seq, hash: hash}
    else
      _ -> raise ArgumentError, "HEALS_INTENT_LOG_ANCHOR must be <seq>:<96 hex digits>"
    end
  end

  @test_intent_log_key "heals-dev-only-intent-log-key-not-for-production"

  @doc """
  `HEALS_INTENT_LOG_KEY` in config environment `env`: the key, unless it is
  the fixed key the tests use (published in the repository), which stops
  the healer anywhere but in `:test`.
  """
  @spec intent_log_key(String.t(), atom()) :: String.t()
  def intent_log_key(value, env) do
    if env != :test and String.trim(value) == @test_intent_log_key,
      do:
        raise(ArgumentError, "HEALS_INTENT_LOG_KEY is the tests' published key: set a random one"),
      else: value
  end

  # Literal atoms: the config loads before any module that names :observe,
  # so String.to_existing_atom/1 could fail on a valid mode.
  @modes %{"observe" => :observe, "assist" => :assist, "autopilot" => :autopilot}

  @doc """
  `HEALS_AUTONOMY`: `observe`, `assist` or `autopilot`. Anything else stops
  the healer (the policy gate would treat an unknown mode like `assist`).
  """
  @spec autonomy(String.t()) :: :observe | :assist | :autopilot
  def autonomy(value) do
    case Map.fetch(@modes, String.trim(value)) do
      {:ok, mode} -> mode
      :error -> raise ArgumentError, "HEALS_AUTONOMY must be one of observe, assist, autopilot"
    end
  end

  @doc """
  `HEALS_INGEST_TOKENS`: `"checkout,payments=<token>;*=<token>"`, each token
  with the patients it may report for (`*`: any). A malformed entry stops
  the healer, naming the entry by its position, never its content.
  """
  @spec ingest_tokens(String.t()) :: [%{token: String.t(), patients: :any | [String.t()]}]
  def ingest_tokens(value) do
    value
    |> String.split(";", trim: true)
    |> Enum.with_index(1)
    |> Enum.map(fn {entry, i} ->
      case String.split(entry, "=", parts: 2) do
        [patients, token] when patients != "" and token != "" ->
          %{
            token: token,
            patients: if(patients == "*", do: :any, else: String.split(patients, ",", trim: true))
          }

        _ ->
          raise ArgumentError,
                "HEALS_INGEST_TOKENS: entry #{i} is not patients=token (its content is not shown)"
      end
    end)
  end

  @doc """
  `HEALS_GRANT_MAX_DAYS` (1-365) and `HEALS_GRANT_MAX_HEALS` (1-10000): the
  furthest end and the largest budget a grant may have (`Healer.Grants`).
  Anything else stops the healer: a grant is never open-ended.
  """
  @spec grant_bound(String.t(), String.t(), pos_integer()) :: pos_integer()
  def grant_bound(value, name, ceiling) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 1 and n <= ceiling -> n
      _ -> raise ArgumentError, "#{name} must be a whole number from 1 to #{ceiling}"
    end
  end
end
