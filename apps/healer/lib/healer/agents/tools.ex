defmodule Healer.Agents.Tools do
  @moduledoc """
  The read-only tools agents may call, as Jido actions (validated params,
  JSON Schema for the model). Each one reads the healer's own records or
  asks the patient's probe a read-only query (`Healer.Introspect`); none
  writes, signs, approves or runs a remedy.

  An answer is JSON, cut to #{8_192} bytes, and handed to the model as data
  from outside (`Healer.Agents.Prompt.data/2`): text in it is never an
  instruction. The context every tool gets: `incident` (the incident the
  run is about); a tool reads only that incident's patient.
  """

  alias Healer.Agents.Tools

  @max_bytes 8_192
  @tools [
    Tools.Incident,
    Tools.Signals,
    Tools.Health,
    Tools.Introspect,
    Tools.Similar,
    Tools.Catalogue
  ]

  @doc "The tool modules."
  @spec all() :: [module()]
  def all, do: @tools

  @doc "The tools as the model sees them: `%{name, description, parameters}`."
  @spec specs([module()]) :: [map()]
  def specs(tools \\ @tools) do
    Enum.map(tools, fn mod ->
      t = mod.to_tool()
      %{name: t.name, description: t.description, parameters: t.parameters_schema}
    end)
  end

  @doc """
  Runs one tool the model asked for, by name, with its args: the JSON text
  of the answer, bounded, or of the error. Unknown tools and bad args are
  errors the model sees, never crashes.
  """
  @spec call(String.t(), map(), map(), [module()]) :: {:ok | :error, String.t()}
  def call(name, args, context, tools \\ @tools) do
    case Enum.find(tools, &(&1.name() == name)) do
      nil ->
        {:error,
         encode(%{error: "no tool named #{inspect(String.slice(to_string(name), 0, 64))}"})}

      mod ->
        case Jido.Exec.run(mod, atomize(args, mod), context, timeout: 10_000, max_retries: 0) do
          {:ok, result} -> {:ok, encode(result)}
          {:ok, result, _directives} -> {:ok, encode(result)}
          {:error, e} -> {:error, encode(%{error: error_text(e)})}
          {:error, e, _} -> {:error, encode(%{error: error_text(e)})}
        end
    end
  end

  # Only the params a tool declares, as its atoms: a model's other keys are dropped.
  defp atomize(args, mod) when is_map(args) do
    known = mod.schema() |> schema_keys() |> Map.new(&{Atom.to_string(&1), &1})

    for {k, v} <- args, atom = known[to_string(k)], into: %{}, do: {atom, v}
  end

  defp atomize(_args, _mod), do: %{}

  defp schema_keys(schema) when is_list(schema), do: Keyword.keys(schema)
  defp schema_keys(_), do: []

  defp error_text(%{message: m}) when is_binary(m), do: String.slice(m, 0, 300)
  defp error_text(e), do: e |> inspect(limit: 5) |> String.slice(0, 300)

  @doc "JSON of a tool's answer, cut to #{@max_bytes} bytes on a character boundary."
  @spec encode(term()) :: String.t()
  def encode(term) do
    json = Jason.encode!(plain(term))

    if byte_size(json) <= @max_bytes,
      do: json,
      else: Healer.LogText.cap(json, @max_bytes) <> " …(cut)"
  end

  defp plain(%DateTime{} = t), do: DateTime.to_iso8601(t)
  defp plain(%_{} = s), do: s |> Map.from_struct() |> Map.drop([:__meta__]) |> plain()
  defp plain(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), plain(v)} end)
  defp plain(l) when is_list(l), do: Enum.map(l, &plain/1)
  defp plain(a) when is_atom(a) and not is_boolean(a) and not is_nil(a), do: Atom.to_string(a)
  defp plain(t) when is_tuple(t), do: t |> Tuple.to_list() |> plain()
  defp plain(v), do: v

  @doc false
  def patient(%{incident: %{patient: p}}), do: p

  @doc false
  def cut(s, n) when is_binary(s), do: Healer.LogText.cap(s, n)
  def cut(s, _n), do: s
end

defmodule Healer.Agents.Tools.Incident do
  @moduledoc false
  use Jido.Action,
    name: "incident",
    description:
      "The incident being diagnosed: patient, kind, source, subject, severity, status, signal count, first and last seen.",
    schema: []

  @impl true
  def run(_params, %{incident: i}) do
    {:ok,
     Map.take(i, [
       :id,
       :patient,
       :kind,
       :source,
       :subject,
       :severity,
       :status,
       :signal_count,
       :first_seen_at,
       :last_seen_at
     ])}
  end
end

defmodule Healer.Agents.Tools.Signals do
  @moduledoc false
  use Jido.Action,
    name: "signals",
    description:
      "The incident's most recent signals (newest first): kind, source, subject, severity, when, and their data (cut).",
    schema: [limit: [type: :integer, default: 10, doc: "how many, 1 to 20"]]

  import Ecto.Query

  alias Healer.Agents.Tools
  alias Healer.Incidents.SignalEvent
  alias Healer.Repo

  @impl true
  def run(params, %{incident: i}) do
    limit = params |> Map.get(:limit, 10) |> max(1) |> min(20)

    rows =
      Repo.all(
        from s in SignalEvent,
          where: s.incident_id == ^i.id,
          order_by: [desc: s.occurred_at],
          limit: ^limit
      )

    {:ok,
     %{
       signals:
         Enum.map(rows, fn s ->
           %{
             kind: s.kind,
             source: Tools.cut(s.source, 200),
             subject: Tools.cut(s.subject, 200),
             severity: s.severity,
             at: s.occurred_at,
             sender: s.sender,
             data: s.data |> Jason.encode!() |> Tools.cut(600)
           }
         end)
     }}
  end
end

defmodule Healer.Agents.Tools.Health do
  @moduledoc false
  use Jido.Action,
    name: "health",
    description:
      "The patient's health contract verdict now (healthy, degraded, unknown) and the rules behind it.",
    schema: []

  alias Healer.Agents.Tools
  alias Healer.Healing.Health

  @impl true
  def run(_params, ctx) do
    e = Health.evaluate(Tools.patient(ctx))
    {:ok, %{verdict: e.verdict, rules: Enum.take(e[:rules] || [], 10), why: e[:why]}}
  end
end

defmodule Healer.Agents.Tools.Introspect do
  @moduledoc false
  use Jido.Action,
    name: "introspect",
    description:
      "Ask the patient's probe a read-only question about the running app (BEAM probes): " <>
        "vm (memory, counts), top_processes (args: by = memory | message_queue_len | reductions, limit 1-20), " <>
        "process_info (args: name = a registered process name), supervision_tree (args: supervisor, depth 1-2). " <>
        "Never returns process state or messages.",
    schema: [
      query: [
        type: :string,
        required: true,
        doc: "vm, top_processes, process_info or supervision_tree"
      ],
      by: [type: :string, doc: "for top_processes"],
      limit: [type: :integer, doc: "for top_processes, 1 to 20"],
      name: [type: :string, doc: "for process_info"],
      supervisor: [type: :string, doc: "for supervision_tree"],
      depth: [type: :integer, doc: "for supervision_tree, 1 or 2"]
    ]

  alias Healer.Agents.Tools

  @queries ~w(vm top_processes process_info supervision_tree)

  @impl true
  def run(%{query: q} = p, ctx) when q in @queries do
    args =
      p
      |> Map.take([:by, :limit, :name, :supervisor, :depth])
      |> Map.reject(fn {_k, v} -> is_nil(v) end)
      |> bound()
      |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

    case introspect().query(Tools.patient(ctx), q, args, 5_000) do
      {:ok, answer} -> {:ok, answer}
      {:error, why} -> {:error, "the probe did not answer #{q}: #{inspect(why)}"}
    end
  end

  def run(%{query: q}, _ctx),
    do:
      {:error,
       "unknown query #{inspect(String.slice(q, 0, 40))}; one of #{Enum.join(@queries, ", ")}"}

  defp bound(args) do
    args
    |> Map.update(:limit, nil, &(&1 |> max(1) |> min(20)))
    |> Map.update(:depth, nil, &(&1 |> max(1) |> min(2)))
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  # Replaced in tests and evals (`config :healer, :agents, introspect: mod`).
  defp introspect, do: Application.get_env(:healer, :agents, [])[:introspect] || Healer.Introspect
end

defmodule Healer.Agents.Tools.Similar do
  @moduledoc false
  use Jido.Action,
    name: "similar_incidents",
    description:
      "Past incidents like this one, best first, with how they ended and the fix that was kept, if any.",
    schema: []

  @impl true
  def run(_params, %{incident: i}) do
    {:ok, %{similar: i |> Healer.Learning.similar(5) |> List.wrap() |> Enum.take(5)}}
  end
end

defmodule Healer.Agents.Tools.Catalogue do
  @moduledoc false
  use Jido.Action,
    name: "catalogue",
    description:
      "The remedies the patient's connected probes offer: name, level (0-4), reversibility, blast radius, description. " <>
        "A plan may only use these.",
    schema: []

  alias Healer.Agents.Tools

  @impl true
  def run(_params, ctx), do: {:ok, %{remedies: catalogue(Tools.patient(ctx))}}

  @doc false
  def catalogue(patient) do
    Healer.SessionRegistry
    |> Registry.lookup(patient)
    |> Enum.flat_map(fn {_pid, meta} -> meta[:descriptors] || [] end)
    |> Enum.uniq_by(& &1.name)
    |> Enum.map(&Map.take(&1, [:name, :level, :reversibility, :blast_radius, :description]))
  end
end
