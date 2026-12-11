defmodule Healer.Approvals.Webhook.Sender do
  @moduledoc """
  Delivers webhook events (`Healer.Approvals.Webhook`): a bounded queue,
  a few deliveries at a time, retries with exponential backoff.

  Config (`:approvals`, `webhook_delivery:`): `max_queue` (#{1_000}: events
  waiting, in flight or due for a retry; past it new events are dropped and
  logged), `max_concurrency` (4), `max_attempts` (8), `base_ms` (1 s, doubled
  each retry, with up to 25% jitter) up to `max_ms` (60 s), `timeout_ms`
  (10 s per attempt). A dropped event never decides anything: requests can
  always be read through the API.
  """
  use GenServer

  require Logger

  alias Healer.Approvals.Webhook
  alias Healer.LogText

  @defaults [
    max_queue: 1_000,
    max_concurrency: 4,
    max_attempts: 8,
    base_ms: 1_000,
    max_ms: 60_000,
    timeout_ms: 10_000
  ]

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Queues an event for a webhook. Never blocks."
  @spec enqueue(map(), map()) :: :ok
  def enqueue(webhook, payload) do
    GenServer.cast(__MODULE__, {:enqueue, webhook, payload})
  end

  @doc false
  # Events waiting, in flight or due for a retry.
  def size, do: GenServer.call(__MODULE__, :size)

  @impl true
  def init(:ok),
    do: {:ok, %{queue: :queue.new(), queued: 0, in_flight: %{}, retrying: 0}}

  @impl true
  def handle_cast({:enqueue, webhook, payload}, s) do
    if total(s) >= cfg(:max_queue) do
      Logger.warning("approvals: webhook #{LogText.quoted(webhook.id)} queue full; event dropped")
      {:noreply, s}
    else
      d = %{id: Ecto.UUID.generate(), webhook: webhook, body: Jason.encode!(payload), attempt: 1}
      {:noreply, pump(%{s | queue: :queue.in(d, s.queue), queued: s.queued + 1})}
    end
  end

  @impl true
  def handle_call(:size, _from, s), do: {:reply, total(s), s}

  @impl true
  def handle_info({ref, result}, s) when is_map_key(s.in_flight, ref) do
    Process.demonitor(ref, [:flush])
    {d, in_flight} = Map.pop(s.in_flight, ref)
    {:noreply, pump(done(d, result, %{s | in_flight: in_flight}))}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, s) when is_map_key(s.in_flight, ref) do
    {d, in_flight} = Map.pop(s.in_flight, ref)
    {:noreply, pump(done(d, {:error, reason}, %{s | in_flight: in_flight}))}
  end

  def handle_info({:retry, d}, s) do
    {:noreply,
     pump(%{s | queue: :queue.in_r(d, s.queue), queued: s.queued + 1, retrying: s.retrying - 1})}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  defp total(s), do: s.queued + map_size(s.in_flight) + s.retrying

  defp pump(s) do
    with true <- map_size(s.in_flight) < cfg(:max_concurrency),
         {{:value, d}, queue} <- :queue.out(s.queue) do
      task = Task.Supervisor.async_nolink(Healer.Approvals.TaskSupervisor, fn -> post(d) end)
      in_flight = Map.put(s.in_flight, task.ref, d)
      pump(%{s | queue: queue, queued: s.queued - 1, in_flight: in_flight})
    else
      _ -> s
    end
  end

  defp done(_d, :ok, s), do: s

  defp done(d, {:error, why}, s) do
    if d.attempt < cfg(:max_attempts) do
      Process.send_after(self(), {:retry, %{d | attempt: d.attempt + 1}}, backoff(d.attempt))
      %{s | retrying: s.retrying + 1}
    else
      Logger.warning(
        "approvals: webhook #{LogText.quoted(d.webhook.id)} delivery #{d.id} failed " <>
          "after #{d.attempt} attempts: #{LogText.quoted(why)}"
      )

      s
    end
  end

  @doc false
  def backoff(attempt) do
    base = min(cfg(:max_ms), cfg(:base_ms) * Integer.pow(2, attempt - 1))
    base + :rand.uniform(max(div(base, 4), 1))
  end

  @doc false
  # One attempt: :ok on a 2xx answer.
  def post(d) do
    uri = URI.parse(d.webhook.url)
    ts = System.os_time(:second)
    timeout = cfg(:timeout_ms)

    headers = [
      {"content-type", "application/json"},
      {"user-agent", "heals-healer"},
      {"heals-delivery", d.id},
      {"heals-timestamp", Integer.to_string(ts)},
      {"heals-signature", "v1=" <> Webhook.sign(d.webhook.secret, ts, d.id, d.body)}
    ]

    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

    with {:ok, conn} <-
           Mint.HTTP.connect(String.to_existing_atom(uri.scheme), uri.host, uri.port,
             mode: :passive,
             protocols: [:http1],
             transport_opts: transport_opts(uri.scheme, d.webhook) ++ [timeout: timeout]
           ),
         {:ok, conn, ref} <- Mint.HTTP.request(conn, "POST", path, headers, d.body) do
      await(conn, ref, nil, timeout)
    else
      {:error, reason} -> {:error, reason}
      {:error, _conn, reason} -> {:error, reason}
    end
  end

  defp transport_opts("https", %{ca_file: ca}) do
    cas = if ca, do: [cacertfile: ca], else: [cacerts: :public_key.cacerts_get()]
    [verify: :verify_peer, versions: [:"tlsv1.3"]] ++ cas
  end

  defp transport_opts(_scheme, _webhook), do: []

  # A receiver's answer is read up to @max_answer bytes, within the timeout
  # overall; a slow or endless one is cut off.
  @max_answer 65_536

  defp await(conn, ref, status, timeout),
    do: await(conn, ref, status, 0, System.monotonic_time(:millisecond) + timeout)

  defp await(conn, ref, status, bytes, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    with true <- left > 0 and bytes <= @max_answer,
         {:ok, conn, responses} <- Mint.HTTP.recv(conn, 0, left) do
      status = Enum.find_value(responses, status, &status_of(&1, ref))
      bytes = bytes + Enum.sum(for {:data, ^ref, data} <- responses, do: byte_size(data))

      if Enum.any?(responses, &match?({:done, ^ref}, &1)),
        do: finish(conn, status),
        else: await(conn, ref, status, bytes, deadline)
    else
      false ->
        Mint.HTTP.close(conn)
        {:error, :answer_too_slow_or_big}

      {:error, conn, reason, _responses} ->
        Mint.HTTP.close(conn)
        {:error, reason}
    end
  end

  defp finish(conn, status) do
    Mint.HTTP.close(conn)
    if status in 200..299, do: :ok, else: {:error, {:status, status}}
  end

  defp status_of({:status, ref, status}, ref), do: status
  defp status_of(_response, _ref), do: nil

  defp cfg(key) do
    opts = Application.get_env(:healer, :approvals, [])[:webhook_delivery] || []
    Keyword.get(opts, key, @defaults[key])
  end
end
