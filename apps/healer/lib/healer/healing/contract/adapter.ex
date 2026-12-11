defmodule Healer.Healing.Contract.Adapter do
  @moduledoc """
  An external contract engine, for rules the native engine
  (`Healer.Healing.Contract.Eval`) doesn't express: OPA/Rego policies, say
  (ADR-0006). A rule `%{name: "...", adapter: MyApp.OPA, args: %{...}}` in
  `config :healer, :contracts` calls `evaluate/2` with the rule's `args` and
  a context; a file of contracts can't name an adapter, since that would
  let a file pick a module.

  The context holds the patient, the window (`from`, `now`), whose signals
  count (`senders`, as `Healer.Healing.Runbooks.allows?/3` takes them; nil
  for anyone) and a `readings` function: `readings.(vital_name)` gives that
  vital's readings in the window, oldest first, bounded as the native
  rules' are. An adapter gets nothing else from the healer.

  It answers `{:ok, :healthy | :degraded | :unknown, evidence}` (a small map
  of facts) or `{:error, reason}`. An error, an exception, a wrong answer or
  running past the evaluation's deadline makes the rule `:unknown`, so a
  broken adapter can never make the healer act; it can only stop it acting
  or fail a verification.

  None ships yet: OPA is the next step (`docs/21-health-contracts.md`).
  """

  @type context :: %{
          patient: String.t(),
          from: DateTime.t(),
          now: DateTime.t(),
          senders: [term()] | nil,
          readings: (String.t() -> [map()])
        }

  @callback evaluate(args :: map(), context()) ::
              {:ok, :healthy | :degraded | :unknown, map()} | {:error, term()}
end
