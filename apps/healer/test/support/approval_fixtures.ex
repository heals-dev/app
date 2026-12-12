defmodule Healer.ApprovalFixtures do
  @moduledoc false
  # Treatments waiting for approval, with a probe session (registered from
  # the test process, no stream) whose descriptors the gate rechecks, and a
  # degraded verdict, so the last approval can start them.

  alias Healer.Approvals
  alias Healer.Healing.Treatment
  alias Healer.ProbeLink.Session
  alias Healer.Repo
  alias HealProtocol.Convert
  alias Heals.V1

  def session(patient, remedies) do
    descriptors =
      Enum.map(remedies, fn r ->
        {:ok, d} = HealCore.Remedy.descriptor(r)
        d
      end)

    hello = %V1.Hello{
      probe_nonce: :crypto.strong_rand_bytes(16),
      patient: patient,
      probe_kind: "fake",
      protocol_version: HealProtocol.version(),
      remedies: Enum.map(descriptors, &Convert.descriptor_to_wire/1)
    }

    {:cont, [%{body: {:welcome, w}}], _s} =
      Session.handle(%V1.ProbeMessage{body: {:hello, hello}}, Session.new())

    {w.session_id, Map.new(descriptors, &{Atom.to_string(&1.name), &1})}
  end

  def degraded(patient) do
    {:ok, _} = Healer.Triage.ingest(Healer.DataCase.signal(patient, %{kind: :crash}))
    :ok
  end

  @doc """
  A treatment of `remedy` waiting for approval, with its request open.
  Options: `proposed_by:`, `origin:`, `runbook:`, `state:`, `params:`, `open:`.
  """
  def waiting(patient, remedy, opts \\ []) do
    {session_id, descriptors} = session(patient, [remedy])
    [{name, d}] = Map.to_list(descriptors)

    t =
      Repo.insert!(%Treatment{
        patient: patient,
        runbook: opts[:runbook] || "(operator)",
        origin: opts[:origin] || "operator",
        proposed_by: opts[:proposed_by],
        executor: opts[:executor] || "patient",
        senders: ["patient"],
        level: d.level,
        steps: [
          %{
            "remedy" => name,
            "params" => opts[:params] || %{},
            "reversibility" => Atom.to_string(d.reversibility)
          }
        ],
        state: opts[:state] || "awaiting_approval",
        decision: "approve",
        reason: "test (needs_approval)",
        session_id: session_id,
        fingerprint: "fp-#{System.unique_integer([:positive])}"
      })

    if Keyword.get(opts, :open, true) do
      {:ok, r} = Approvals.open(t, nil, descriptors)
      {t, r}
    else
      {t, nil}
    end
  end
end
