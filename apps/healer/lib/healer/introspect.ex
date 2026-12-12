defmodule Healer.Introspect do
  @moduledoc """
  Asks a connected probe a read-only question (`Query` in the protocol): the
  tool agents will use to look inside a running app. See
  `HealProbe.Queries` for what a BEAM probe answers.

      Healer.Introspect.query("patient_zero", "top_processes", %{"by" => "message_queue_len"})
      #=> {:ok, %{"by" => "message_queue_len", "processes" => [...]}}

  The probe decides what it answers and how much: queries are listed in its
  Hello, run with a time limit, and never return process state or messages.
  """

  alias HealProtocol.JSON
  alias Heals.V1

  @type error :: :no_probe | :unsupported_query | :timeout | :stream_closed | {:probe, String.t()}

  @doc "Asks the first connected probe of `patient` that offers `name`."
  @spec query(String.t(), String.t(), map(), timeout()) :: {:ok, map()} | {:error, error()}
  def query(patient, name, args \\ %{}, timeout \\ 5_000) do
    with {:ok, stream} <- probe(patient, name) do
      ask(stream, patient, name, args, timeout)
    end
  end

  @doc "The patients with at least one connected probe, and what each probe offers."
  @spec probes() :: [map()]
  def probes do
    Healer.SessionRegistry
    |> Registry.select([{{:"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.map(fn {patient, meta} ->
      meta
      |> Map.take([:session_id, :probe_kind, :remedies, :queries, :connected_at])
      |> Map.put(:patient, patient)
    end)
  end

  defp probe(patient, name) do
    case Registry.lookup(Healer.SessionRegistry, patient) do
      [] -> {:error, :no_probe}
      sessions -> offering(sessions, name)
    end
  end

  defp offering(sessions, name) do
    case Enum.find(sessions, fn {_pid, meta} -> name in (meta[:queries] || []) end) do
      {_pid, %{stream: stream}} when not is_nil(stream) -> {:ok, stream}
      _ -> {:error, :unsupported_query}
    end
  end

  # The wire has one number type, so counts arrive as floats: 145.0 means 145.
  defp whole(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, whole(v)} end)
  defp whole(list) when is_list(list), do: Enum.map(list, &whole/1)
  defp whole(f) when is_float(f) and f == trunc(f), do: trunc(f)
  defp whole(other), do: other

  defp ask(stream, patient, name, args, timeout) do
    id = Ecto.UUID.generate()
    {:ok, _} = Registry.register(Healer.QueryRegistry, id, patient)

    try do
      msg = %V1.HealerMessage{
        body: {:query, %V1.Query{query_id: id, name: name, args: JSON.to_struct(args)}}
      }

      GRPC.Server.send_reply(stream, msg)

      receive do
        {:query_result, ^id, %V1.QueryResult{ok: true, result: result}} ->
          {:ok, whole(JSON.from_struct(result))}

        {:query_result, ^id, %V1.QueryResult{error: error}} ->
          {:error, {:probe, error}}
      after
        timeout -> {:error, :timeout}
      end
    rescue
      # The probe doesn't read its replies: the send gave up (send_timeout).
      GRPC.RPCError -> {:error, :timeout}
    catch
      :exit, _ -> {:error, :stream_closed}
    after
      Registry.unregister(Healer.QueryRegistry, id)
    end
  end
end
