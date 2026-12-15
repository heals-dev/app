defmodule Healer.Approvals.Webhook.Sender do
  @moduledoc """
  Delivers webhook events (`Healer.Approvals.Webhook`): a bounded queue,
  a few deliveries at a time, retries with exponential backoff.

  Config (`:approvals`, `webhook_delivery:`): `max_queue` (#{1_000}: events
  waiting, in flight or due for a retry; past it new events are dropped and
  logged), `max_queue_per_webhook` (#{250}: one webhook's share of it),
  `max_queue_per_patient` (#{25}: one patient's share of a webhook's),
  `max_queue_per_principal` (#{50}: the share of a webhook's of the
  requests charged to one sender, so a sender that reports for many
  patients can't crowd out the others' by flooding requests for its
  patients). Those two are shared fairly (`Healer.FairShare`): past one,
  an event is still queued for a treatment's executor (and apart for one
  a person proposed) within the patient's share, or a patient within the
  principal's, holding less than the share divided by the number holding
  events, up to twice the share; so a patient's own requests can't crowd
  out the event for an operator probe's treatment of it.
  `max_concurrency` (4), `max_concurrency_per_webhook` (1: one slow
  receiver never holds every slot), `max_attempts` (8), `base_ms` (1 s,
  doubled each retry, with up to 25% jitter) up to `max_ms` (60 s),
  `timeout_ms` (10 s per attempt). A retry goes to the back of the queue,
  behind first deliveries. A newer event about a request whose earlier one
  still waits in the queue replaces it, in its place. A dropped event never
  decides anything: requests can always be read through the API.
  """
  use GenServer

  require Logger

  alias Healer.Approvals.Webhook
  alias Healer.FairShare
  alias Healer.LogText

  @defaults [
    max_queue: 1_000,
    max_queue_per_webhook: 250,
    max_queue_per_patient: 25,
    max_queue_per_principal: 50,
    max_concurrency: 4,
    max_concurrency_per_webhook: 1,
    max_attempts: 8,
    base_ms: 1_000,
    max_ms: 60_000,
    timeout_ms: 10_000
  ]

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Queues an event for a webhook. Never blocks. `about`: the request's
  `patient`, `principal` (the sender it is charged to), `executor` and
  `origin` (the treatment's), for their shares, and `request` id, to
  replace a waiting event about the same request.
  """
  @spec enqueue(map(), map(), map()) :: :ok
  def enqueue(webhook, payload, about \\ %{}) do
    GenServer.cast(__MODULE__, {:enqueue, webhook, payload, about})
  end

  @doc false
  # Events waiting, in flight or due for a retry.
  def size, do: GenServer.call(__MODULE__, :size)

  @impl true
  def init(:ok),
    do: {:ok, %{queue: :queue.new(), queued: 0, in_flight: %{}, retrying: 0, held: %{}}}

  @impl true
  def handle_cast({:enqueue, webhook, payload, about}, s) do
    d = %{
      id: Ecto.UUID.generate(),
      webhook: webhook,
      body: Jason.encode!(payload),
      attempt: 1,
      patient: about[:patient],
      principal: about[:principal],
      request: about[:request],
      lane: {about[:executor], about[:origin] == "operator"}
    }

    cond do
      (queue = replaced(s.queue, d)) != nil ->
        {:noreply, %{s | queue: queue}}

      total(s) >= cfg(:max_queue) or held(s, webhook.id) >= cfg(:max_queue_per_webhook) or
          not Enum.all?(shares(d), &admit?(s, &1)) ->
        Logger.warning(
          "approvals: webhook #{LogText.quoted(webhook.id)} queue full; event dropped"
        )

        {:noreply, s}

      true ->
        s = Enum.reduce(shares(d), hold(s, webhook.id), &hold_share(&2, &1))
        {:noreply, pump(%{s | queue: :queue.in(d, s.queue), queued: s.queued + 1})}
    end
  end

  # The shares an event counts in, `{key, sub-key, cap}`: the patient's of
  # the webhook, between the treatments' executors (and a person's
  # proposals apart), and the principal's of the webhook, between its
  # patients. Fair share past the cap (Healer.FairShare).
  defp shares(d) do
    [
      {{d.webhook.id, d[:patient]}, d[:lane], cfg(:max_queue_per_patient)},
      {{d.webhook.id, :principal, d[:principal]}, d[:patient], cfg(:max_queue_per_principal)}
    ]
  end

  defp admit?(s, {key, sub, cap}),
    do: FairShare.admit?(held(s, key), cap, held(s, {key, sub}), held(s, {key, :holders}))

  defp hold_share(s, {key, sub, _cap}) do
    s = s |> hold(key) |> hold({key, sub})
    if held(s, {key, sub}) == 1, do: hold(s, {key, :holders}), else: s
  end

  defp release_share(s, {key, sub, _cap}) do
    s = s |> unhold(key) |> unhold({key, sub})
    if held(s, {key, sub}) == 0, do: unhold(s, {key, :holders}), else: s
  end

  # The queue with an event about the same request (still waiting, not yet
  # sent) replaced by the newer one, or nil.
  defp replaced(_queue, %{request: nil}), do: nil

  defp replaced(queue, d) do
    list = :queue.to_list(queue)

    case Enum.find_index(list, &(&1.webhook.id == d.webhook.id and &1.request == d.request)) do
      nil -> nil
      i -> list |> List.replace_at(i, d) |> :queue.from_list()
    end
  end

  # One webhook's (or one webhook's for one patient) events waiting, in
  # flight or due for a retry.
  defp held(s, key), do: Map.get(s.held, key, 0)

  defp hold(s, key), do: %{s | held: Map.update(s.held, key, 1, &(&1 + 1))}

  defp release(s, d), do: Enum.reduce(shares(d), unhold(s, d.webhook.id), &release_share(&2, &1))

  defp unhold(s, key) do
    case held(s, key) do
      n when n <= 1 -> %{s | held: Map.delete(s.held, key)}
      n -> %{s | held: Map.put(s.held, key, n - 1)}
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

  # A retry waits behind the first deliveries already queued.
  def handle_info({:retry, d}, s) do
    {:noreply,
     pump(%{s | queue: :queue.in(d, s.queue), queued: s.queued + 1, retrying: s.retrying - 1})}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  defp total(s), do: s.queued + map_size(s.in_flight) + s.retrying

  # Starts the oldest queued deliveries whose webhook has a free slot, within
  # max_concurrency in all.
  defp pump(s) do
    if map_size(s.in_flight) < cfg(:max_concurrency) do
      per = cfg(:max_concurrency_per_webhook)
      busy = s.in_flight |> Map.values() |> Enum.frequencies_by(& &1.webhook.id)
      {ready, rest} = s.queue |> :queue.to_list() |> pick(busy, per)

      if ready, do: pump(start(ready, rest, s)), else: s
    else
      s
    end
  end

  defp start(d, rest, s) do
    task = Task.Supervisor.async_nolink(Healer.Approvals.TaskSupervisor, fn -> post(d) end)
    in_flight = Map.put(s.in_flight, task.ref, d)
    %{s | queue: :queue.from_list(rest), queued: s.queued - 1, in_flight: in_flight}
  end

  defp pick(list, busy, per) do
    case Enum.find_index(list, &(Map.get(busy, &1.webhook.id, 0) < per)) do
      nil -> {nil, list}
      i -> {Enum.at(list, i), List.delete_at(list, i)}
    end
  end

  defp done(d, :ok, s), do: release(s, d)

  defp done(d, {:error, why}, s) do
    if d.attempt < cfg(:max_attempts) do
      Process.send_after(self(), {:retry, %{d | attempt: d.attempt + 1}}, backoff(d.attempt))
      %{s | retrying: s.retrying + 1}
    else
      Logger.warning(
        "approvals: webhook #{LogText.quoted(d.webhook.id)} delivery #{d.id} failed " <>
          "after #{d.attempt} attempts: #{LogText.quoted(why)}"
      )

      release(s, d)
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

    headers =
      [{"content-type", "application/json"}, {"user-agent", "heals-healer"}] ++ signed(d, ts)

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

  # A chat webhook has no secret: its URL is the secret, and chat services
  # take no signature.
  defp signed(%{webhook: %{secret: secret}} = d, ts) when is_binary(secret),
    do: [
      {"heals-delivery", d.id},
      {"heals-timestamp", Integer.to_string(ts)},
      {"heals-signature", "v1=" <> Webhook.sign(secret, ts, d.id, d.body)}
    ]

  defp signed(_d, _ts), do: []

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
