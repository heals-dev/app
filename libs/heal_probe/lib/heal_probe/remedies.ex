defmodule HealProbe.Remedies do
  @moduledoc """
  The patient's remedy allow-list.

  It is fixed when the probe starts. Every module is checked against the
  `HealCore.Remedy` behaviour, and the probe refuses to start if one is
  invalid or two share a name. Misconfiguration fails at boot, not mid-incident.

  Remedies run in the caller's process, never inside this server, so a slow or
  crashing remedy can't take the allow-list down with it.
  """
  use GenServer

  alias HealCore.Remedy

  @type token :: {name :: atom(), undo :: term()}

  def start_link(modules) when is_list(modules) do
    GenServer.start_link(__MODULE__, modules, name: __MODULE__)
  end

  @doc "The descriptors of the registered remedies, sorted by name."
  @spec list() :: [Remedy.descriptor()]
  def list do
    __MODULE__
    |> GenServer.call(:all)
    |> Enum.map(fn {_name, {_module, descriptor}} -> descriptor end)
    |> Enum.sort_by(& &1.name)
  end

  @doc """
  Validates `params` with the remedy's own `validate/1`, then applies it.
  Returns `{:ok, token}`; keep the token to roll back.

  `guard` runs after the validation and right before the remedy is applied:
  an answer of `{:error, reason}` stops the step there, unapplied, as
  `{:error, {:refused, reason}}`.
  The executor reads its kill switch and the session in it, since a
  validation can take a while.
  """
  @spec run(atom(), map(), (-> :ok | {:error, term()})) :: {:ok, token()} | {:error, term()}
  def run(name, params \\ %{}, guard \\ fn -> :ok end)
      when is_atom(name) and is_map(params) and is_function(guard, 0) do
    with {:ok, module} <- lookup(name),
         {:ok, params} <- module.validate(params),
         :ok <- guarded(guard),
         {:ok, undo} <- module.apply(params) do
      {:ok, {name, undo}}
    end
  end

  defp guarded(guard) do
    case guard.() do
      :ok -> :ok
      {:error, reason} -> {:error, {:refused, reason}}
    end
  end

  @doc "Undoes a remedy with the token that `run/2` returned."
  @spec rollback(token()) :: :ok | {:error, term()}
  def rollback({name, undo}) when is_atom(name) do
    with {:ok, module} <- lookup(name), do: module.rollback(undo)
  end

  @doc "The module registered under `name`."
  @spec module(atom()) :: {:ok, module()} | {:error, {:unknown_remedy, atom()}}
  def module(name) when is_atom(name), do: lookup(name)

  defp lookup(name) do
    case GenServer.call(__MODULE__, {:lookup, name}) do
      {:ok, _module} = found -> found
      :error -> {:error, {:unknown_remedy, name}}
    end
  end

  @impl true
  def init(modules) do
    Enum.reduce_while(modules, {:ok, %{}}, fn module, {:ok, acc} ->
      case Remedy.descriptor(module) do
        {:ok, %{name: name}} when is_map_key(acc, name) ->
          {:halt, {:stop, {:duplicate_remedy, name}}}

        {:ok, %{name: name} = descriptor} ->
          {:cont, {:ok, Map.put(acc, name, {module, descriptor})}}

        {:error, reason} ->
          {:halt, {:stop, reason}}
      end
    end)
  end

  @impl true
  def handle_call(:all, _from, registry), do: {:reply, registry, registry}

  def handle_call({:lookup, name}, _from, registry) do
    reply =
      case Map.fetch(registry, name) do
        {:ok, {module, _descriptor}} -> {:ok, module}
        :error -> :error
      end

    {:reply, reply, registry}
  end
end
