defmodule Healer.Healing.Evidence do
  @moduledoc """
  Evidence before action (`docs/23-security-response.md`). For a security
  incident, the healer puts a read-only evidence step first in the
  treatment, for each pod or deployment its steps name (`plan/2`), when the
  bound probe offers one (heal-k8s `capture_evidence`): the pod spec, image
  digests, the NetworkPolicies that select the pod and, when heal-k8s runs
  with `--evidence-logs`, recent log lines (redacted best-effort),
  captured before anything changes. The step is in the treatment's steps, so
  the approver sees it and the approval covers it.

  What a probe captured comes back in its result (`TreatmentResult.evidence`)
  and is kept by `store/3`: bounded as a signal's data is
  (`Healer.Triage.bound/2`: at most #{64} entries in a map or list, #{4_096}
  values, #{128 * 1024} bytes of JSON, strings cut to #{16 * 1024} bytes),
  in `treatment_evidence`, with its SHA-384 (over its canonical JSON, map
  keys sorted) written to the intent log (`evidence`, with the step, the
  row and its size). The intent log proves the evidence wasn't changed
  since, and the evidence itself, which can hold whatever a container
  logged, stays out of the append-only log. An evidence step that
  brings no evidence, or whose evidence can't be stored, fails, and the
  treatment goes no further: nothing acts before its evidence is kept.

  Evidence is data, never instructions: it is never logged, a report sets
  every string of it in a code span (`Healer.Learning.Scribe`), and nothing
  in the healer reads it to decide anything.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Healer.Healing.IntentLog
  alias Healer.Repo
  alias Healer.Triage
  alias HealProtocol.JSON

  @timestamps_opts [type: :utc_datetime_usec]

  schema "treatment_evidence" do
    field :treatment_id, :binary_id
    field :step, :integer
    field :data, :map
    field :sha384, :string
    field :bytes, :integer
    field :captured_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @remedy "capture_evidence"
  @limits %{entries: 64, elements: 4_096, bytes: 128 * 1024, string: 16 * 1024}
  # Evidence steps of one treatment: one per pod or deployment its steps
  # name, at most this many.
  @max_steps 3

  @doc "The evidence remedy a probe offers, by name."
  @spec remedy() :: String.t()
  def remedy, do: @remedy

  @doc """
  The evidence steps to put first in a security treatment of `steps`, given
  the bound session's remedy descriptors: one `capture_evidence` step for
  each distinct `"workload"` (`pod/<name>` or `deployment/<name>`, with the
  step's `"namespace"`) the steps name, at most #{@max_steps}, marked
  `"added" => "evidence"`. `{steps, why}`: none when the probe doesn't
  offer it (`not_offered`) or no step names a pod or deployment
  (`no_workload`).
  """
  @spec plan([map()], map()) :: {[map()], String.t()}
  def plan(steps, descriptors) do
    targets =
      steps
      |> Enum.map(&target(&1[:params] || &1["params"] || %{}))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.take(@max_steps)

    cond do
      not Map.has_key?(descriptors, @remedy) -> {[], "not_offered"}
      targets == [] -> {[], "no_workload"}
      true -> {Enum.map(targets, &%{remedy: @remedy, params: &1, added: "evidence"}), "planned"}
    end
  end

  defp target(%{"workload" => "pod/" <> _ = w} = p), do: with_namespace(w, p)
  defp target(%{"workload" => "deployment/" <> _ = w} = p), do: with_namespace(w, p)
  defp target(_params), do: nil

  defp with_namespace(w, %{"namespace" => ns}) when is_binary(ns),
    do: %{"workload" => w, "namespace" => ns}

  defp with_namespace(w, _params), do: %{"workload" => w}

  @doc """
  Keeps the evidence a probe returned for step `step` of treatment `id`:
  bounded, stored, and its digest written to the intent log. `{:ok,
  evidence}` or `{:error, why}`.
  """
  @spec store(Ecto.UUID.t(), non_neg_integer(), Google.Protobuf.Struct.t() | nil) ::
          {:ok, t()} | {:error, :no_evidence | :not_recorded}
  def store(_id, _step, nil), do: {:error, :no_evidence}

  def store(id, step, %Google.Protobuf.Struct{} = s) do
    data = s |> JSON.from_struct() |> Triage.bound(@limits)
    json = encode(data)
    digest = hash(json)

    row =
      Repo.insert!(%__MODULE__{
        treatment_id: id,
        step: step,
        data: data,
        sha384: digest,
        bytes: byte_size(json),
        captured_at: DateTime.utc_now()
      })

    case IntentLog.append(id, "evidence", %{
           step: step,
           evidence: row.id,
           sha384: digest,
           bytes: row.bytes
         }) do
      {:ok, _} -> {:ok, row}
      _ -> {:error, :not_recorded}
    end
  rescue
    _ -> {:error, :not_recorded}
  catch
    :exit, _ -> {:error, :not_recorded}
  end

  @doc "A treatment's evidence, in step order (at most `limit`)."
  @spec for_treatment(Ecto.UUID.t(), pos_integer()) :: [t()]
  def for_treatment(id, limit \\ 8),
    do:
      Repo.all(
        from e in __MODULE__,
          where: e.treatment_id == ^id,
          order_by: [asc: e.step, asc: e.id],
          limit: ^limit
      )

  @doc """
  The digest `store/3` wrote for `data`: SHA-384 of its canonical JSON
  (lowercase hex), to check stored evidence against its intent log entry.
  """
  @spec digest(map()) :: String.t()
  def digest(data), do: data |> encode() |> hash()

  defp encode(data), do: data |> canonical() |> Jason.encode!()
  defp hash(json), do: :sha384 |> :crypto.hash(json) |> Base.encode16(case: :lower)

  # Map keys sorted, as [key, value] pairs: the same data always encodes the
  # same.
  defp canonical(%{} = m),
    do: m |> Enum.map(fn {k, v} -> [to_string(k), canonical(v)] end) |> Enum.sort()

  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v
end
