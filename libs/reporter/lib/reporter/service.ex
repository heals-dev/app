# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0

defmodule Reporter.Service do
  @moduledoc """
  The reporter as a long-running process, for the container image.

  Settings come from environment variables and are checked once at start, so a
  bad setting stops the process before it listens.

    * `REPORTER_PORT` (default 8080): the HTTP listener.
    * `REPORTER_SECRET` (16+ characters): the HMAC key for `POST /record`.
    * `REPORTER_JSONL_PATH`, `REPORTER_METRICS_PATH`, `REPORTER_RSS_PATH`,
      `REPORTER_OSV_DIR`: turn a sink on by setting its path.
    * `REPORTER_WEBHOOK_URL` and `REPORTER_WEBHOOK_SECRET`: turn the webhook on.
    * `REPORTER_<SINK>_DETAIL`: `none` (default), `stack` or `full`, per sink.
      `<SINK>` is JSONL, METRICS, RSS, OSV or WEBHOOK.

  Endpoints: `GET /healthz`, and `POST /record` (see `Reporter.HTTP`).
  """

  use GenServer

  alias Reporter.{Record, Strip}

  @kinds %{
    "incident" => :incident,
    "treatment" => :treatment,
    "verdict" => :verdict,
    "remedy" => :remedy,
    "report" => :report
  }

  @details %{"none" => :none, "stack" => :stack, "full" => :full}

  @file_sinks [
    {"JSONL", Reporter.Sink.JSONL, :path, "REPORTER_JSONL_PATH"},
    {"METRICS", Reporter.Sink.Metrics, :path, "REPORTER_METRICS_PATH"},
    {"RSS", Reporter.Sink.RSS, :path, "REPORTER_RSS_PATH"},
    {"OSV", Reporter.Sink.OSV, :dir, "REPORTER_OSV_DIR"}
  ]

  # --- settings -------------------------------------------------------------

  @doc "Reads and checks the settings from an environment map. Pure, so it can be tested."
  @spec settings(map()) :: {:ok, map()} | {:error, term()}
  def settings(env) do
    with {:ok, port} <- port(env),
         {:ok, secret} <- secret(env),
         {:ok, sinks} <- sinks(env) do
      {:ok, %{port: port, secret: secret, sinks: sinks}}
    end
  end

  defp port(env) do
    case Integer.parse(Map.get(env, "REPORTER_PORT", "8080")) do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _ -> {:error, :bad_port}
    end
  end

  defp secret(env) do
    case Map.get(env, "REPORTER_SECRET", "") do
      "" -> {:error, :missing_secret}
      secret when byte_size(secret) < 16 -> {:error, :secret_too_short}
      secret -> {:ok, secret}
    end
  end

  defp sinks(env) do
    with {:ok, file} <- file_sinks(env),
         {:ok, hook} <- webhook(env) do
      case file ++ hook do
        [] -> {:error, :no_sink_configured}
        all -> Reporter.Config.enabled(all)
      end
    end
  end

  defp file_sinks(env) do
    Enum.reduce_while(@file_sinks, {:ok, []}, fn {name, module, key, var}, {:ok, acc} ->
      case Map.get(env, var, "") do
        "" ->
          {:cont, {:ok, acc}}

        path ->
          case detail(env, name) do
            {:ok, level} ->
              {:cont, {:ok, [%{module: module, enabled: true, detail: level, opts: %{key => path}} | acc]}}

            {:error, _} = err ->
              {:halt, err}
          end
      end
    end)
    |> then(fn
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end)
  end

  defp webhook(env) do
    case Map.get(env, "REPORTER_WEBHOOK_URL", "") do
      "" ->
        {:ok, []}

      url ->
        with {:ok, level} <- detail(env, "WEBHOOK") do
          secret = blank_to_nil(Map.get(env, "REPORTER_WEBHOOK_SECRET", ""))
          {:ok, [%{module: Reporter.Sink.Webhook, enabled: true, detail: level, opts: %{url: url, secret: secret}}]}
        end
    end
  end

  defp detail(env, name) do
    case Map.get(@details, Map.get(env, "REPORTER_#{name}_DETAIL", "none")) do
      nil -> {:error, {:bad_detail, name}}
      level -> {:ok, level}
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  # --- records --------------------------------------------------------------

  @doc "Builds a record from a decoded JSON object. Only known fields are read; text is stripped."
  @spec record(term()) :: {:ok, Record.t()} | {:error, String.t()}
  def record(%{} = map) do
    with {:ok, kind} <- kind(map["kind"]),
         {:ok, at} <- time(map["at"]) do
      {:ok,
       %Record{
         kind: kind,
         at: at,
         stack: stack(map["stack"]),
         signal: text(map["signal"]),
         remedy: text(map["remedy"]),
         verdict: text(map["verdict"]),
         recipe: text(map["recipe"]),
         postmortem: text(map["postmortem"]),
         detail: text(map["detail"])
       }}
    end
  end

  def record(_), do: {:error, "not an object"}

  defp kind(k) when is_binary(k) do
    case Map.fetch(@kinds, k) do
      {:ok, kind} -> {:ok, kind}
      :error -> {:error, "unknown kind"}
    end
  end

  defp kind(_), do: {:error, "unknown kind"}

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> {:error, "bad time"}
    end
  end

  defp time(_), do: {:error, "bad time"}

  defp stack(%{} = s) do
    for {k, v} <- s, is_binary(k), is_binary(v), into: %{}, do: {Strip.clean(k), Strip.clean(v)}
  end

  defp stack(_), do: %{}

  defp text(v) when is_binary(v), do: Strip.clean(v)
  defp text(_), do: nil

  # --- process --------------------------------------------------------------

  def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)

  @impl true
  def init(%{sinks: sinks}) do
    case Reporter.open(sinks) do
      {:ok, open} -> {:ok, %{sinks: open}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:emit, record}, _from, state) do
    {sinks, failures} = Reporter.emit(record, state.sinks)

    for {module, reason} <- failures,
        do: IO.warn("reporter sink #{inspect(module)} failed: #{inspect(reason)}")

    {:reply, :ok, %{state | sinks: sinks}}
  end

  @doc "Sends one record to the open sinks."
  def emit(record), do: GenServer.call(__MODULE__, {:emit, record})
end
