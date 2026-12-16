defmodule Healer.AgentsConfigTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  setup do
    agents = Application.get_env(:healer, :agents, [])
    on_exit(fn -> Application.put_env(:healer, :agents, agents) end)
    :ok
  end

  test "the model label: its name, else the model, else the module" do
    assert Healer.Agents.model_label({M, name: "frontier", model: "x"}) == "frontier"
    assert Healer.Agents.model_label({M, model: "qwen2.5:7b"}) == "qwen2.5:7b"
    assert Healer.Agents.model_label({M, []}) == "M"
  end

  test "the configured model: the module it names, else none (the agents' default)" do
    Application.put_env(:healer, :agents, model: [model: "m"])
    assert {nil, [model: "m"]} = Healer.Agents.model()
    Application.put_env(:healer, :agents, model: [module: M, model: "m"])
    assert {M, _} = Healer.Agents.model()
  end

  test "agents switched on in a build without them are logged at boot" do
    refute Healer.Agents.installed?()
    Application.put_env(:healer, :agents, enabled: true)
    assert capture_log(fn -> Healer.Agents.warn_if_missing() end) =~ "heals-healer-agents"
    Application.put_env(:healer, :agents, enabled: false)
    assert capture_log(fn -> Healer.Agents.warn_if_missing() end) == ""
  end
end
