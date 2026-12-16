defmodule Healer.Agents.OpenAIModelTest do
  @moduledoc "The OpenAI-compatible model connection, against a fake server."
  use ExUnit.Case, async: false

  alias Healer.Agents.{Model, Tools}
  alias Healer.Healing.Policy

  @port 17_498

  defmodule Fake do
    @moduledoc false
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      req = Jason.decode!(body)

      send(
        :persistent_term.get({__MODULE__, :test}),
        {:request, conn.request_path, req, get_req_header(conn, "authorization")}
      )

      message =
        if req["tools"] in [nil, []],
          do: %{"role" => "assistant", "content" => ~s({"steps": []})},
          else: %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{
                "id" => "call_1",
                "type" => "function",
                "function" => %{"name" => "introspect", "arguments" => ~s({"query":"vm"})}
              }
            ]
          }

      resp = %{
        "id" => "x",
        "object" => "chat.completion",
        "created" => 1,
        "model" => req["model"],
        "choices" => [%{"index" => 0, "message" => message, "finish_reason" => "stop"}],
        "usage" => %{"prompt_tokens" => 11, "completion_tokens" => 7, "total_tokens" => 18}
      }

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(resp))
    end
  end

  setup do
    :persistent_term.put({Fake, :test}, self())
    start_supervised!({Bandit, plug: Fake, ip: {127, 0, 0, 1}, port: @port})
    on_exit(fn -> :persistent_term.erase({Fake, :test}) end)
    %{opts: [model: "qwen2.5:7b", base_url: "http://127.0.0.1:#{@port}/v1"]}
  end

  test "a tool call comes back as name and decoded args, with usage", %{opts: opts} do
    tools = Tools.specs([Tools.Introspect])

    messages = [
      %{role: "system", content: "s"},
      %{role: "user", content: "u"},
      %{
        role: "assistant",
        content: "",
        tool_calls: [%{id: "c0", name: "introspect", args: %{"query" => "vm"}}]
      },
      %{role: "tool", tool_call_id: "c0", content: "{}"},
      %{role: "assistant", content: "ok"}
    ]

    assert {:ok,
            %{
              tool_calls: [%{id: "call_1", name: "introspect", args: %{"query" => "vm"}}],
              usage: %{input: 11, output: 7}
            }} = Model.OpenAI.chat(messages, tools, opts)

    assert_received {:request, "/v1/chat/completions", req, _auth}
    assert req["model"] == "qwen2.5:7b"
    assert [%{"function" => %{"name" => "introspect"}}] = req["tools"]
  end

  test "text without tools; a key from a file; a missing key file is an error", %{opts: opts} do
    file = Path.join(System.tmp_dir!(), "heals-model-key-#{System.unique_integer([:positive])}")
    File.write!(file, "sk-test\n")
    on_exit(fn -> File.rm(file) end)

    assert {:ok, %{text: ~s({"steps": []}), tool_calls: []}} =
             Model.OpenAI.chat(
               [%{role: "user", content: "u"}],
               [],
               Keyword.put(opts, :api_key_file, file)
             )

    assert_received {:request, _, _, ["Bearer sk-test"]}

    assert {:error, {:api_key_file, :enoent}} =
             Model.OpenAI.chat(
               [%{role: "user", content: "u"}],
               [],
               Keyword.put(opts, :api_key_file, file <> "-gone")
             )
  end

  test "an unreachable server is an error, never a crash" do
    assert {:error, _} =
             Model.OpenAI.chat([%{role: "user", content: "u"}], [],
               model: "m",
               base_url: "http://127.0.0.1:1/v1",
               timeout_ms: 500
             )
  end

  test "the configured model, and the scripted one without a script" do
    assert {Model.OpenAI, _} = Model.configured()
    assert {:error, :no_script} = Model.Scripted.chat([], [], [])
  end

  test "the gate turns an agent's auto into approve" do
    assert {:approve, :agent_proposed} =
             Policy.tighten({:auto, :autonomy}, %{
               origin: "agent",
               state: nil,
               level: 1,
               reversible?: true
             })
  end
end
