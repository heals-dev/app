defmodule HealAgents.Application do
  @moduledoc """
  The agents' application: `HealAgents.Runner`, which runs the agents on
  incidents when `config :healer, :agents, enabled: true`. Started after
  the healer, which it depends on.
  """
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([HealAgents.Runner],
      strategy: :one_for_one,
      name: HealAgents.Supervisor
    )
  end
end
