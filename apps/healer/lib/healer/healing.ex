defmodule Healer.Healing do
  @moduledoc """
  From incident to treatment. Listens to incidents opening and updating
  (`[:healer, :incident, :opened | :updated]` telemetry) and, one at a time:

  1. skips the incident if a treatment for it is running or was proposed
     within the cooldown, or if the patient already has one running;
  2. asks the runbooks for a plan (`Healer.Healing.Runbooks`); no plan, no
     treatment;
  3. asks the policy gate (`Healer.Healing.Policy`) with the current verdict,
     the remedies the patient's probes offer, budgets and autonomy mode;
  4. records the treatment with its decision, writes `proposed` to the intent
     log, and starts the executor when the decision is `:auto`. `:approve` and
     `:suggest` wait for `approve/1`.

  Config: `config :healer, :healing` (window, settle and step timings,
  `mode`, per-patient `modes`, `kill_switch`, `limits`, `cooldown_ms`).
  """
  use GenServer

  require Logger

  import Ecto.Query

  alias Healer.Healing.{Executor, Health, IntentLog, Policy, Runbooks, Signer, Treatment}
  alias Healer.Incidents.Incident
  alias Healer.Repo

  @active ~w(approved applying verifying rolling_back)
  @events [[:healer, :incident, :opened], [:healer, :incident, :updated]]

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Approves a treatment waiting for a human, and starts it."
  @spec approve(Ecto.UUID.t()) :: :ok | {:error, :not_found | {:not_awaiting, String.t()}}
  def approve(id), do: GenServer.call(__MODULE__, {:approve, id})

  @doc "A patient's treatments, newest first."
  @spec treatments(String.t()) :: [Treatment.t()]
  def treatments(patient),
    do:
      Repo.all(from t in Treatment, where: t.patient == ^patient, order_by: [desc: t.inserted_at])

  @doc false
  def set_state!(%Treatment{} = t, state, reason \\ nil) do
    changes = if reason, do: %{state: state, reason: reason}, else: %{state: state}
    t |> Ecto.Changeset.change(changes) |> Repo.update!()
  end

  @doc false
  def update_step!(%Treatment{} = t, index, changes) do
    steps = List.update_at(t.steps, index, &Map.merge(&1, changes))
    t |> Ecto.Changeset.change(steps: steps) |> Repo.update!()
  end

  @impl true
  def init(:ok) do
    interrupt_leftovers()
    :telemetry.attach_many({__MODULE__, self()}, @events, &__MODULE__.handle_event/4, self())
    {:ok, %{}}
  end

  @doc false
  def handle_event(_event, _measurements, %{incident: incident}, pid) do
    if Application.fetch_env!(:healer, :healing)[:enabled],
      do: GenServer.cast(pid, {:incident, incident})
  end

  @impl true
  def handle_cast({:incident, %Incident{status: "open"} = incident}, s) do
    consider(incident)
    {:noreply, s}
  rescue
    e ->
      Logger.error("healer: could not consider incident #{incident.id}: #{Exception.message(e)}")
      {:noreply, s}
  end

  def handle_cast({:incident, _closed}, s), do: {:noreply, s}

  @impl true
  def handle_call({:approve, id}, _from, s) do
    case Repo.get(Treatment, id) do
      nil ->
        {:reply, {:error, :not_found}, s}

      %Treatment{state: state} = t when state in ["awaiting_approval", "suggested"] ->
        t = set_state!(t, "approved")
        {:ok, _} = IntentLog.append(t.id, "approved", %{by: "operator"})
        start(t)
        {:reply, :ok, s}

      %Treatment{state: state} ->
        {:reply, {:error, {:not_awaiting, state}}, s}
    end
  end

  # Treatments a previous run of the healer left mid-flight: nobody knows what
  # state the probe is in, so they freeze the patient (`interrupted`).
  defp interrupt_leftovers do
    from(t in Treatment, where: t.state in @active)
    |> Repo.update_all(set: [state: "interrupted", reason: "the healer stopped mid-treatment"])
  rescue
    _ -> :ok
  end

  defp consider(incident) do
    with false <- busy?(incident),
         {:ok, plan} <- Runbooks.match(incident) do
      propose(incident, plan)
    end
  end

  defp busy?(incident) do
    cooldown = DateTime.add(DateTime.utc_now(), -cfg(:cooldown_ms), :millisecond)

    Repo.exists?(
      from t in Treatment,
        where:
          (t.incident_id == ^incident.id and (t.state in @active or t.inserted_at > ^cooldown)) or
            (t.patient == ^incident.patient and t.state in @active)
    )
  end

  defp propose(incident, plan) do
    descriptors = descriptors(incident.patient)
    steps = Enum.map(plan.steps, &%{remedy: &1.remedy, params: &1.params})
    {decision, why} = Policy.decide(steps, context(incident, descriptors))
    known = Enum.map(steps, &descriptors[&1.remedy]) |> Enum.reject(&is_nil/1)

    t =
      Repo.insert!(%Treatment{
        patient: incident.patient,
        incident_id: incident.id,
        fingerprint: incident.fingerprint,
        runbook: plan.name,
        level: Policy.level(known),
        steps:
          Enum.map(steps, fn st ->
            d = descriptors[st.remedy]

            %{
              "remedy" => st.remedy,
              "params" => st.params,
              "reversibility" => d && Atom.to_string(d.reversibility)
            }
          end),
        state: state_for(decision),
        decision: Atom.to_string(decision),
        reason: "#{plan.reason} (#{why})"
      })

    {:ok, _} =
      IntentLog.append(t.id, "proposed", %{
        incident: incident.id,
        runbook: plan.name,
        decision: decision,
        why: why,
        steps: t.steps
      })

    Logger.info("healer: #{incident.patient} #{plan.name}: #{decision} (#{why})")
    if decision == :auto, do: start(t)
  end

  defp state_for(:auto), do: "approved"
  defp state_for(:approve), do: "awaiting_approval"
  defp state_for(:suggest), do: "suggested"
  defp state_for(:deny), do: "denied"

  defp start(t),
    do: {:ok, _} = DynamicSupervisor.start_child(Healer.ExecutorSupervisor, {Executor, t})

  defp context(incident, descriptors) do
    limits = cfg(:limits)
    since = DateTime.add(DateTime.utc_now(), -limits.window_ms, :millisecond)
    acted = ~w(approved applying verifying kept rolling_back rolled_back rollback_failed)

    %{
      mode: Map.get(cfg(:modes), incident.patient, cfg(:mode)),
      kill_switch?: cfg(:kill_switch),
      signer_ready?: Signer.ready?(),
      verdict: Health.verdict(incident.patient),
      descriptors: descriptors,
      frozen?:
        Repo.exists?(
          from t in Treatment,
            where:
              t.patient == ^incident.patient and t.state in ["rollback_failed", "interrupted"]
        ),
      recent_for_patient:
        count(
          from t in Treatment,
            where: t.patient == ^incident.patient and t.state in ^acted and t.inserted_at > ^since
        ),
      recent_for_fingerprint:
        count(
          from t in Treatment,
            where:
              t.fingerprint == ^incident.fingerprint and t.state in ^acted and
                t.inserted_at > ^since
        ),
      limits: limits
    }
  end

  defp count(query), do: Repo.aggregate(query, :count)

  # What the patient's connected probes offer, by remedy name.
  defp descriptors(patient) do
    Healer.SessionRegistry
    |> Registry.lookup(patient)
    |> Enum.flat_map(fn {_pid, meta} -> meta[:descriptors] || [] end)
    |> Map.new(&{to_string(&1.name), &1})
  end

  defp cfg(key), do: Application.fetch_env!(:healer, :healing)[key]
end
