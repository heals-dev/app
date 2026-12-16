defmodule Healer.Agents.Model do
  @moduledoc """
  The model connection for agents (`docs/25-agents.md`, ADR-0005): one call,
  messages and tools in, text, tool calls and token usage out. Local first:
  the default is an OpenAI-compatible server on this host (Ollama, vLLM,
  llama.cpp, LM Studio), through jido_ai's req_llm (`__MODULE__.OpenAI`).
  `__MODULE__.Scripted` replays recorded answers, for tests and evals.

  Messages are plain maps: `%{role: "system" | "user" | "assistant" |
  "tool", content: text}`, an assistant's with `tool_calls: [%{id, name,
  args}]`, a tool's with `tool_call_id`. Tools: `%{name, description,
  parameters}` (JSON Schema).
  """

  @type message :: %{
          required(:role) => String.t(),
          required(:content) => String.t(),
          optional(atom()) => term()
        }
  @type tool :: %{name: String.t(), description: String.t(), parameters: map()}
  @type call :: %{id: String.t(), name: String.t(), args: map()}
  @type reply :: %{
          text: String.t(),
          tool_calls: [call()],
          usage: %{input: non_neg_integer(), output: non_neg_integer()}
        }

  @callback chat([message()], [tool()], keyword()) :: {:ok, reply()} | {:error, term()}

  @doc "The configured model: `{module, opts}` from `config :healer, :agents, model: ...`."
  @spec configured() :: {module(), keyword()}
  def configured do
    cfg = Application.get_env(:healer, :agents, [])[:model] || []
    {Keyword.get(cfg, :module, __MODULE__.OpenAI), cfg}
  end

  @doc "The name a run records for a model."
  @spec label({module(), keyword()}) :: String.t()
  def label({mod, opts}), do: opts[:name] || "#{inspect(mod)}:#{opts[:model] || "?"}"

  @doc """
  The cost of a reply's usage in US dollars, from `prices` (per million
  tokens, `%{model => {input, output}}`); 0 for a model without a price
  (a local one).
  """
  @spec cost(String.t(), map(), map()) :: float()
  def cost(model, %{input: i, output: o}, prices) do
    case Map.get(prices || %{}, model) do
      {pi, po} -> (i * pi + o * po) / 1_000_000
      _ -> 0.0
    end
  end
end

defmodule Healer.Agents.Model.OpenAI do
  @moduledoc """
  Any OpenAI-compatible chat server, through req_llm. Options (`config
  :healer, :agents, model: [...]`):

    * `base_url`: default `http://127.0.0.1:11434/v1` (Ollama on this host);
    * `model`: the model id, e.g. `qwen2.5:7b`;
    * `api_key_file`: a file holding the key, for a server that needs one
      (a cloud model); never the key itself in config;
    * `timeout_ms`: per call, default 120 000;
    * `temperature`: default 0.
  """
  @behaviour Healer.Agents.Model

  @impl true
  def chat(messages, tools, opts) do
    model =
      ReqLLM.model!(%{
        provider: :openai,
        id: Keyword.fetch!(opts, :model),
        base_url: Keyword.get(opts, :base_url, "http://127.0.0.1:11434/v1"),
        extra: %{openai_compatible_backend: :ollama}
      })

    with {:ok, key} <- key(opts[:api_key_file]),
         {:ok, resp} <-
           ReqLLM.generate_text(model, context(messages),
             tools: Enum.map(tools, &tool/1),
             api_key: key,
             temperature: Keyword.get(opts, :temperature, 0) * 1.0,
             receive_timeout: Keyword.get(opts, :timeout_ms, 120_000)
           ) do
      {:ok,
       %{
         text: ReqLLM.Response.text(resp) || "",
         tool_calls: Enum.map(ReqLLM.Response.tool_calls(resp), &call/1),
         usage: %{
           input: get_in(resp.usage, [:input_tokens]) || 0,
           output: get_in(resp.usage, [:output_tokens]) || 0
         }
       }}
    end
  rescue
    e -> {:error, {:model, Exception.message(e)}}
  end

  # A local server needs no key; req_llm wants one anyway.
  defp key(nil), do: {:ok, "unused"}

  defp key(file) do
    case File.read(file) do
      {:ok, k} -> {:ok, String.trim(k)}
      {:error, why} -> {:error, {:api_key_file, why}}
    end
  end

  defp context(messages) do
    messages
    |> Enum.map(fn
      %{role: "system", content: c} ->
        ReqLLM.Context.system(c)

      %{role: "user", content: c} ->
        ReqLLM.Context.user(c)

      %{role: "assistant", tool_calls: [_ | _] = calls} = m ->
        ReqLLM.Context.assistant(m[:content] || "",
          tool_calls: Enum.map(calls, &{&1.name, &1.args, id: &1.id})
        )

      %{role: "assistant", content: c} ->
        ReqLLM.Context.assistant(c)

      %{role: "tool", tool_call_id: id, content: c} ->
        ReqLLM.Context.tool_result(id, c)
    end)
    |> ReqLLM.Context.new()
  end

  defp tool(t),
    do:
      ReqLLM.tool(
        name: t.name,
        description: t.description,
        parameter_schema: t.parameters,
        # The agent runs tools itself, checked; req_llm never does.
        callback: fn _ -> {:error, :not_run_here} end
      )

  defp call(tc) do
    args =
      case Jason.decode(tc.function[:arguments] || tc.function["arguments"] || "{}") do
        {:ok, %{} = a} -> a
        _ -> %{}
      end

    %{id: tc.id, name: tc.function[:name] || tc.function["name"], args: args}
  end
end

defmodule Healer.Agents.Model.Scripted do
  @moduledoc """
  Replays answers: `opts[:script]` is a function of the messages so far
  (and the tools), or a list of replies taken in order. For tests and for
  eval replays, so the harness and the checks run without a model.
  """
  @behaviour Healer.Agents.Model

  @impl true
  def chat(messages, tools, opts) do
    case opts[:script] do
      fun when is_function(fun, 2) -> fun.(messages, tools)
      fun when is_function(fun, 1) -> fun.(messages)
      _ -> {:error, :no_script}
    end
  end
end
