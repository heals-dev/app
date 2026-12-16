defmodule Healer.Agents do
  @moduledoc """
  What the healer itself knows of the Phase 3 agents (`docs/25-agents.md`).
  The agents live in their own repository (heals-dev/agents: `heal_agents`,
  on `agent_kit`), which only the `heals-healer-agents` image carries; the
  default healer has none of their dependencies. The healer keeps their config (`config :healer, :agents`),
  their runs (`Healer.Agents.Run`) and the label of the model in force, which
  grants for agent fixes check eval scores against (`Healer.Grants`).
  """

  require Logger

  @doc "The agents' config: `config :healer, :agents, ...`."
  @spec config() :: keyword()
  def config, do: Application.get_env(:healer, :agents, [])

  @doc "Whether the agents are switched on."
  @spec enabled?() :: boolean()
  def enabled?, do: config()[:enabled] == true

  @doc "Whether this build carries the agents (the heal_agents application)."
  @spec installed?() :: boolean()
  def installed?, do: Application.spec(:heal_agents, :vsn) != nil

  @doc """
  The model in force: `{module, opts}` from `config :healer, :agents, model:
  [...]`; the module is `nil` unless `module:` names one (the agents then
  use their default). The healer only names it.
  """
  @spec model() :: {module() | nil, keyword()}
  def model do
    cfg = config()[:model] || []
    {Keyword.get(cfg, :module), cfg}
  end

  @doc """
  The name runs and eval scores record for a model: its `name:`, else the
  model it asks for (`"qwen2.5:7b"`), else its module.
  """
  @spec model_label({module() | nil, keyword()}) :: String.t()
  def model_label({mod, opts}), do: opts[:name] || opts[:model] || inspect(mod)

  @doc """
  At boot: agents switched on in a build without them run nowhere, which an
  operator should hear about rather than wait for.
  """
  @spec warn_if_missing() :: :ok
  def warn_if_missing do
    if enabled?() and not installed?() do
      Logger.warning(
        "agents are enabled (config :healer, :agents) but this healer is built without them: " <>
          "use the heals-healer-agents image"
      )
    end

    :ok
  end
end
