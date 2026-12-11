defmodule Healer.Healing.Health do
  @moduledoc """
  The built-in health contract (`docs/10-known-good-and-policies.md`), kept
  deliberately small for now:

    * no probe connected for the patient → `:unknown` (never act on it);
    * a crash or a supervisor giving up in the window → `:degraded`;
    * otherwise → `:healthy`.

  `since:` limits the window to failures that happened after a moment, which
  is how a treatment is verified: healthy through its settle window. It goes by
  when a failure occurred, not when it arrived, so a crash from just before
  the fix that arrives in the next batch doesn't count against it. A failure's
  time is never later than its arrival plus 30 s (`Healer.Incident.Case`), and
  the query is also bounded by arrival time.

  `senders:` (a list as `Healer.Healing.Runbooks.allows?/3` takes it) counts
  only failures from those principals. A treatment is verified with its
  runbook's senders and executor, so a principal the runbook leaves out (say
  the patient's own app, for a runbook only heal-k8s may trigger) can't make
  the verdict `:degraded` and have the treatment undone. Without it, a
  failure from anyone counts.
  """

  import Ecto.Query

  alias HealCore.Verdict
  alias Healer.Healing.Runbooks
  alias Healer.Incidents.SignalEvent
  alias Healer.Repo

  @failure_kinds ["crash", "supervisor_gave_up"]

  @spec verdict(String.t(), keyword()) :: Verdict.t()
  def verdict(patient, opts \\ []) do
    window = Keyword.get(opts, :window_ms, cfg(:window_ms))
    since = Keyword.get(opts, :since, DateTime.add(DateTime.utc_now(), -window, :millisecond))
    senders = Keyword.get(opts, :senders)

    cond do
      Registry.lookup(Healer.SessionRegistry, patient) == [] -> :unknown
      failures_since?(patient, since, senders) -> :degraded
      true -> :healthy
    end
  end

  @max_skew_ms 30_000

  defp failures_since?(patient, since, senders) do
    arrived_after = DateTime.add(since, -@max_skew_ms, :millisecond)

    failures =
      from e in SignalEvent,
        where:
          e.patient == ^patient and e.kind in @failure_kinds and e.occurred_at > ^since and
            e.received_at > ^arrived_after

    case senders do
      nil ->
        Repo.exists?(failures)

      senders ->
        failures
        |> select([e], e.sender)
        |> distinct(true)
        |> Repo.all()
        |> Enum.any?(fn sender ->
          Enum.any?(senders, &Runbooks.allows?(&1, sender, patient))
        end)
    end
  end

  defp cfg(key), do: Application.fetch_env!(:healer, :healing)[key]
end
