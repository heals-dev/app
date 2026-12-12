defmodule Healer.Ingest.Access do
  @moduledoc """
  Who may send what through HTTP ingest.

  Each ingest token names the patients it may report for, the way
  `multi_patient_probes` does for probes:

      config :healer, :http_ingest,
        tokens: [
          %{token: "...", patients: ["checkout", "payments"], id: "shop-collector"},
          %{token: "...", patients: :any, probe_kinds: true},
          %{token: "...", patients: ["payments"], id: "falco", security: true}
        ]

  An entry with `security: true` is a security source: every signal it
  sends makes its incident a security incident (`Healer.Healing.Security`).

  Each entry is the sender `ingest:<id>` (in triage's caps, and for a
  runbook's `senders:`), or without `id:` `ingest:` and the first 12 hex
  digits of its token's SHA-256; the short form is `ingest:token`.

  `token: "..."` is the short form of one token for every patient
  (`patients: :any`). Tokens are at least #{32} bytes. Without any token,
  ingest needs the explicit `insecure_loopback: true`
  (`HEALS_INGEST_INSECURE_LOOPBACK=1`, for local development): it then only
  starts on loopback (`Healer.Ingest.Transport`), any local sender may name
  any patient, and requests must name a loopback host (`Host:`), so a web
  page can't reach it through DNS rebinding.

  The probe-only kinds `crash` and `supervisor_gave_up` are what runbooks
  act on fastest, and a probe reports them for its own patient. Ingest may not
  send them unless the token allows it (`probe_kinds: true`, or
  `allow_probe_kinds: true` for the short form and for loopback without a
  token).

  A request carries at most `max_signals` signals (default 500); the rest are
  reported as rejected.
  """

  alias HealCore.Signal

  @probe_kinds [:crash, :supervisor_gave_up]
  @default_max_signals 500
  @min_token_bytes 32

  @typedoc "What one sender may do."
  @type grant :: %{
          required(:patients) => :any | [String.t()],
          required(:probe_kinds) => boolean(),
          required(:principal) => String.t(),
          optional(:loopback) => true
        }

  @doc "The configured tokens, normalised. Raises on a malformed entry."
  # Each token is a principal for triage's caps (`Healer.Triage`) and for
  # runbooks' `senders:`: the short form is `ingest:token`; an entry of
  # `tokens` is `ingest:<id>` with its `id:`, else `ingest:` and the first 12
  # hex digits of the token's SHA-256. Never its place in the list: removing
  # or reordering an entry would hand one token's principal to another. The
  # token itself never leaves this module.
  @spec tokens(keyword()) :: [
          %{
            token: String.t(),
            patients: :any | [String.t()],
            probe_kinds: boolean(),
            principal: String.t()
          }
        ]
  def tokens(cfg) do
    short =
      case cfg[:token] do
        nil ->
          []

        token ->
          [
            %{
              token: token,
              patients: :any,
              probe_kinds: cfg[:allow_probe_kinds] == true,
              principal: "ingest:token"
            }
          ]
      end

    short ++ Enum.map(cfg[:tokens] || [], &entry/1)
  end

  defp entry(%{token: token, patients: patients} = e),
    do: %{
      token: token,
      patients: patients,
      probe_kinds: Map.get(e, :probe_kinds) == true,
      principal: "ingest:" <> (Map.get(e, :id) || fingerprint(token)),
      security: Map.get(e, :security) == true
    }

  defp entry(other),
    do:
      raise(
        ArgumentError,
        "http_ingest token entry needs token and patients: #{inspect(Map.drop(other, [:token]))}"
      )

  defp fingerprint(token) when is_binary(token),
    do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower) |> binary_part(0, 12)

  defp fingerprint(_token), do: "invalid"

  @doc "Checks the token config at startup."
  @spec validate(keyword()) :: :ok | {:error, String.t()}
  def validate(cfg) do
    with :ok <- ids(cfg[:tokens] || []),
         tokens = tokens(cfg),
         :ok <- unique(tokens) do
      tokens |> Enum.map(&check/1) |> Enum.find(:ok, &(&1 != :ok))
    end
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  @id_re ~r/\A[a-z0-9][a-z0-9._-]{0,31}\z/

  defp ids(entries) do
    if Enum.all?(entries, &(not is_map(&1) or valid_id?(Map.get(&1, :id)))),
      do: :ok,
      else: {:error, "HTTP ingest token id must match #{Regex.source(@id_re)}"}
  end

  defp valid_id?(nil), do: true
  defp valid_id?(id), do: is_binary(id) and Regex.match?(@id_re, id) and id != "token"

  # Two entries with one principal would share caps and runbook senders;
  # one token value in two entries (with different ids, or the short form
  # and an entry) would get the first entry's grant only.
  defp unique(tokens) do
    if distinct?(tokens, & &1.principal) and distinct?(tokens, & &1.token),
      do: :ok,
      else: {:error, "HTTP ingest tokens must differ, and so must their ids"}
  end

  defp distinct?(tokens, field), do: length(Enum.uniq_by(tokens, field)) == length(tokens)

  defp check(e) do
    cond do
      not is_binary(e.token) or e.token == "" ->
        {:error, "HTTP ingest token is empty: set a token or remove it"}

      byte_size(e.token) < @min_token_bytes ->
        {:error,
         "HTTP ingest token is shorter than #{@min_token_bytes} bytes: use a long random token"}

      not patients?(e.patients) ->
        {:error, "HTTP ingest token patients must be :any or a list of patient names"}

      true ->
        :ok
    end
  end

  defp patients?(:any), do: true

  defp patients?(list) when is_list(list) and list != [],
    do: Enum.all?(list, &(is_binary(&1) and &1 != ""))

  defp patients?(_), do: false

  @doc """
  Whether this sender may send OTLP JSON: a token for one patient, or
  tokenless loopback ingest (development, where any local sender may name
  any patient anyway). OTLP JSON is checked and decoded whole, so a sender
  for several patients (a shared collector) exports protobuf, where one
  app's bad record is left out on its own.
  """
  @spec otlp_json?(grant()) :: boolean()
  def otlp_json?(%{loopback: true}), do: true
  def otlp_json?(%{patients: [_one]}), do: true
  def otlp_json?(_grant), do: false

  @doc "Whether tokenless loopback ingest was explicitly allowed."
  @spec insecure_loopback?(keyword()) :: boolean()
  def insecure_loopback?(cfg), do: cfg[:insecure_loopback] == true

  @doc "Whether this config has any token."
  @spec tokens?(keyword()) :: boolean()
  def tokens?(cfg), do: tokens(cfg) != []

  @doc """
  The grant for a request's bearer token: `{:ok, grant}`, or `:error` when
  tokens are configured and none matches. An empty bearer never matches.
  """
  @spec grant(keyword(), String.t()) :: {:ok, grant()} | :error
  def grant(cfg, bearer) do
    case tokens(cfg) do
      [] ->
        if insecure_loopback?(cfg),
          do:
            {:ok,
             %{
               patients: :any,
               probe_kinds: cfg[:allow_probe_kinds] == true,
               principal: "ingest:loopback",
               loopback: true
             }},
          else: :error

      _ when bearer == "" ->
        :error

      tokens ->
        case Enum.reduce(tokens, nil, &match(bearer, &1, &2)) do
          nil -> :error
          e -> {:ok, Map.take(e, [:patients, :probe_kinds, :principal])}
        end
    end
  end

  # Compares against every token, so the time doesn't tell which one matched.
  defp match(bearer, e, found) do
    if Plug.Crypto.secure_compare(bearer, e.token) and is_nil(found), do: e, else: found
  end

  @doc """
  The signals this grant allows, at most `max_signals` of them, shared
  evenly between their patients (`share/2`), and how many were refused.
  Signals the grant doesn't allow take no room: a sender's records for
  another patient can't crowd out the ones it may send.
  """
  @spec admit([Signal.t()], grant(), keyword()) :: {[Signal.t()], non_neg_integer()}
  def admit(signals, grant, cfg) do
    max = cfg[:max_signals] || @default_max_signals
    allowed = signals |> Enum.filter(&allowed?(&1, grant)) |> share(max)
    {allowed, length(signals) - length(allowed)}
  end

  @doc """
  At most `max` of `signals`; when they don't all fit, taken in turn from
  each patient's (`turns/1`), so one patient with many signals in a request
  shared with others (a collector's batch) keeps at most an even share.
  """
  @spec share([Signal.t()], non_neg_integer()) :: [Signal.t()]
  def share(signals, max) when length(signals) <= max, do: signals
  def share(signals, max), do: signals |> turns() |> Enum.take(max)

  @doc """
  `signals` in turns: each patient's first, then each one's second, and so
  on (patients in the order they first appear, each one's in its own order).
  """
  @spec turns([Signal.t()]) :: [Signal.t()]
  def turns(signals) do
    {ranked, _} =
      Enum.map_reduce(signals, %{}, fn s, seen ->
        {first, rank} = Map.get(seen, s.patient, {map_size(seen), 0})
        {{{rank, first}, s}, Map.put(seen, s.patient, {first, rank + 1})}
      end)

    ranked |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  defp allowed?(%Signal{patient: patient, kind: kind}, grant) do
    patient_ok = grant.patients == :any or patient in grant.patients
    kind_ok = grant.probe_kinds or kind not in @probe_kinds
    patient_ok and kind_ok
  end
end
