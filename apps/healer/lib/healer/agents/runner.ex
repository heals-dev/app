defmodule Healer.Agents.Run do
  @moduledoc "One run of an agent on an incident (`Healer.Agents.Runner`)."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}

  schema "agent_runs" do
    field :incident_id, :binary_id
    field :patient, :string
    field :agent, :string
    field :role, :string
    field :mode, :string
    field :model, :string
    field :status, :string
    field :error, :string
    field :output, :map
    field :input_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :tool_calls, :integer, default: 0
    field :cost_usd, :float, default: 0.0
    field :wall_ms, :integer, default: 0
    field :treatment_id, :binary_id
    field :comparison, :map
    timestamps(type: :utc_datetime_usec)
  end
end

defmodule Healer.Agents.Runner do
  @moduledoc """
  Runs the agents on incidents (`docs/25-agents.md`). Off unless
  `config :healer, :agents, enabled: true`:

      config :healer, :agents,
        enabled: true,
        mode: :shadow,                 # or :propose
        model: [model: "qwen2.5:7b", base_url: "http://127.0.0.1:11434/v1"],
        delay_ms: 15_000,              # let an incident's first signals arrive
        max_runs_per_hour: 30,
        daily_tokens: 2_000_000,
        prices: %{}                    # "model" => {input, output} USD per million

  When an incident opens, after `delay_ms`, the Diagnostician (or the agent
  configured as `diagnostician:`) and then the Planner run, one incident at
  a time per patient, at most `max_runs_per_hour` and `daily_tokens` in
  all; past either, runs are skipped and counted. Each run is recorded
  (`Healer.Agents.Run`): model, tokens, cost, wall time, output.

  In `:propose` mode a valid plan is proposed through
  `Healer.Healing.propose/3` with `origin: "agent"`: it waits for a person
  like an operator's proposal, and no grant covers it. In `:shadow` mode
  nothing is proposed. Either way, when the incident closes the plan is
  compared with what people approved and what was kept (`comparison`).
  """
  use GenServer

  import Ecto.Query

  require Logger

  alias Healer.Agents.{Model, Run}
  alias Healer.Healing.Treatment
  alias Healer.Incidents.Incident
  alias Healer.{LogText, Repo}

  @events [[:healer, :incident, :opened], [:healer, :incident, :closed]]

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    :telemetry.detach({__MODULE__, :incidents})
    :telemetry.attach_many({__MODULE__, :incidents}, @events, &__MODULE__.handle_event/4, nil)
    {:ok, %{running: %{}, hour: [], skipped: 0}}
  end

  @doc false
  def handle_event([:healer, :incident, event], _m, %{incident: i}, _cfg) do
    if enabled?(), do: GenServer.cast(__MODULE__, {event, i.id, i.patient})
  end

  @impl true
  def handle_cast({:opened, id, patient}, s) do
    Process.send_after(self(), {:run, id, patient}, cfg(:delay_ms, 15_000))
    {:noreply, s}
  end

  def handle_cast({:closed, id, _patient}, s) do
    Task.Supervisor.start_child(Healer.Healing.Tasks, fn -> compare(id) end)
    {:noreply, s}
  end

  @impl true
  def handle_info({:run, id, patient}, s) do
    now = System.monotonic_time(:millisecond)
    hour = Enum.filter(s.hour, &(now - &1 < 3_600_000))

    cond do
      Map.has_key?(s.running, patient) ->
        {:noreply, %{s | hour: hour}}

      length(hour) >= cfg(:max_runs_per_hour, 30) or
          tokens_today() >= cfg(:daily_tokens, 2_000_000) ->
        Logger.warning(
          "agents: run for #{LogText.quoted(patient)} skipped: over the run or token budget"
        )

        {:noreply, %{s | hour: hour, skipped: s.skipped + 1}}

      true ->
        {:ok, pid} = Task.Supervisor.start_child(Healer.Healing.Tasks, fn -> run(id) end)
        Process.monitor(pid)
        {:noreply, %{s | hour: [now | hour], running: Map.put(s.running, patient, pid)}}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, s),
    do: {:noreply, %{s | running: Map.reject(s.running, fn {_p, x} -> x == pid end)}}

  @doc """
  Runs the agents on one incident now, whatever the config says about
  triggers (the shell, evals): `{:ok, %{diagnosis: run, plan: run}}`.
  Options: `model:` (`{module, opts}`), `mode:`, `diagnostician:`,
  `planner:` (modules implementing `Healer.Agent`).
  """
  @spec run(Ecto.UUID.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(incident_id, opts \\ []) do
    with %Incident{} = i <- Repo.get(Incident, incident_id) || {:error, :not_found} do
      model = opts[:model] || Model.configured()
      mode = opts[:mode] || cfg(:mode, :shadow)
      diag = opts[:diagnostician] || cfg(:diagnostician, Healer.Agents.Diagnostician)
      d = timed(diag, %{incident: i}, %{model: model}, i, mode, model)
      p = plan(d, opts[:planner] || Healer.Agents.Planner, i, mode, model)
      {:ok, %{diagnosis: d, plan: p}}
    end
  end

  # The Planner runs on a diagnosis that came back; in :propose mode its
  # plan goes to people.
  defp plan(%Run{status: "ok", output: out}, planner, i, mode, model) do
    diagnosis = %{
      root_cause: out["root_cause"],
      tags: out["tags"],
      confidence: out["confidence"],
      summary: out["summary"]
    }

    p = timed(planner, %{incident: i, diagnosis: diagnosis}, %{model: model}, i, mode, model)
    if mode == :propose, do: propose(p, i), else: p
  end

  defp plan(_d, _planner, _i, _mode, _model), do: nil

  defp timed(agent, input, ctx, i, mode, model) do
    t0 = System.monotonic_time(:millisecond)

    {status, output, error, usage} =
      try do
        case agent.run(input, ctx) do
          {:ok, out, usage} -> {"ok", out, nil, usage}
          {:error, why, usage} -> {"error", nil, inspect(why, limit: 5), usage}
        end
      rescue
        e -> {"error", nil, Exception.message(e), Healer.Agent.zero()}
      end

    label = Model.label(model)

    Repo.insert!(%Run{
      incident_id: i.id,
      patient: i.patient,
      agent: agent.name(),
      role: Atom.to_string(agent.role()),
      mode: Atom.to_string(mode),
      model: label,
      status: status,
      error: error && LogText.cap(error, 255),
      output: output && json(output),
      input_tokens: usage.input,
      output_tokens: usage.output,
      tool_calls: Map.get(usage, :tool_calls, 0),
      cost_usd: Model.cost(label, usage, cfg(:prices, %{})),
      wall_ms: System.monotonic_time(:millisecond) - t0
    })
  end

  defp json(out), do: out |> Jason.encode!() |> Jason.decode!()

  # A valid plan goes to people as the agent's proposal; the gate decides
  # the rest. Recorded on the run.
  defp propose(
         %Run{status: "ok", output: %{"valid" => true, "steps" => [_ | _] = steps}} = run,
         i
       ) do
    steps = Enum.map(steps, &%{remedy: &1["remedy"], params: &1["params"] || %{}})

    case Healer.Healing.propose(i.id, steps, by: "agent:planner", origin: "agent") do
      {:ok, t} ->
        run |> Ecto.Changeset.change(treatment_id: t.id) |> Repo.update!()

      {:error, why} ->
        run
        |> Ecto.Changeset.change(error: LogText.cap("not proposed: #{inspect(why)}", 255))
        |> Repo.update!()
    end
  end

  defp propose(run, _i), do: run

  @doc """
  Compares an incident's latest plan with what people did: `matched` (a
  kept treatment used the same remedies), `differed` (one was kept, with
  other remedies), `none_kept` (nothing was kept), or `no_plan`. Written to
  the plan's run.
  """
  @spec compare(Ecto.UUID.t()) :: map() | nil
  def compare(incident_id) do
    run =
      Repo.one(
        from r in Run,
          where: r.incident_id == ^incident_id and r.role == "plan",
          order_by: [desc: r.inserted_at],
          limit: 1
      )

    if run, do: compared(run, incident_id)
  end

  defp compared(run, incident_id) do
    kept =
      Repo.all(
        from t in Treatment,
          where: t.incident_id == ^incident_id and t.state == "kept" and t.origin != "agent",
          select: t.steps
      )

    mine = (run.output["steps"] || []) |> Enum.map(& &1["remedy"]) |> Enum.sort()
    theirs = Enum.map(kept, fn steps -> steps |> Enum.map(& &1["remedy"]) |> Enum.sort() end)
    c = %{"outcome" => outcome(mine, theirs), "plan" => mine, "kept" => theirs}
    run |> Ecto.Changeset.change(comparison: c) |> Repo.update!()
    c
  end

  defp outcome([], _theirs), do: "no_plan"
  defp outcome(_mine, []), do: "none_kept"
  defp outcome(mine, theirs), do: if(mine in theirs, do: "matched", else: "differed")

  @doc "Tokens used today (UTC), every agent."
  @spec tokens_today() :: non_neg_integer()
  def tokens_today do
    today = DateTime.utc_now() |> DateTime.to_date() |> DateTime.new!(~T[00:00:00])

    Repo.one(
      from r in Run,
        where: r.inserted_at >= ^today,
        select: coalesce(sum(r.input_tokens + r.output_tokens), 0)
    ) || 0
  end

  @doc "Runs, tokens and cost per day and model (newest first, 30 days)."
  @spec usage() :: [map()]
  def usage do
    Repo.all(
      from r in Run,
        group_by: [fragment("date(?)", r.inserted_at), r.model],
        order_by: [desc: fragment("date(?)", r.inserted_at)],
        limit: 30,
        select: %{
          day: fragment("date(?)", r.inserted_at),
          model: r.model,
          runs: count(r.id),
          input_tokens: sum(r.input_tokens),
          output_tokens: sum(r.output_tokens),
          cost_usd: sum(r.cost_usd)
        }
    )
  end

  defp enabled?, do: cfg(:enabled, false) == true
  defp cfg(key, default), do: Keyword.get(Application.get_env(:healer, :agents, []), key, default)
end
