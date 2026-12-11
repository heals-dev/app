defmodule Orders.Checkout do
  @moduledoc """
  The checkout hop. In flow mode (`CHECKOUT_URL` set and checkout has
  answered `/healthz` once) an order goes to checkout's `POST /checkout`:
  2.5 s per try, one retry after 200 ms on a connection error (nothing was
  charged then; payments dedups by order id anyway). A failure is the order's
  failure, and is reported as a dependency symptom: a `vital` signal, source
  `dependency_degraded`, subject `checkout`. No runbook treats it: checkout's
  own probe (or heal-k8s) reports the root cause.

  Standalone (`CHECKOUT_URL` unset, or checkout not answering yet: checked
  every 2 s, readiness waits up to 10 s for the first answer) the hop is
  simulated and succeeds at once.
  """
  use GenServer
  require Logger

  def start_link(url), do: GenServer.start_link(__MODULE__, url, name: __MODULE__)

  @doc "flow or standalone."
  def mode,
    do: if(:persistent_term.get({__MODULE__, :reached}, false), do: "flow", else: "standalone")

  @doc "Whether the first check is done (readiness)."
  def checked?, do: :persistent_term.get({__MODULE__, :checked}, false)

  @doc "Places the order with checkout: `{:ok, body}` or `{:error, hop, reason}`."
  def place(%{id: id, amount: amount}) do
    url = :persistent_term.get({__MODULE__, :url}, nil)

    if mode() == "flow" do
      body = Jason.encode!(%{order_id: id, amount: amount})

      case post(url <> "/checkout", body, 1) do
        {:ok, resp} ->
          {:ok, resp}

        {:error, hop, reason} ->
          degraded(reason)
          {:error, hop, reason}
      end
    else
      {:ok, %{"status" => "paid", "confirmation" => "sent", "simulated" => true}}
    end
  end

  defp post(url, body, retries) do
    req = {String.to_charlist(url), [], ~c"application/json", body}

    case :httpc.request(:post, req, [timeout: 2_500, connect_timeout: 1_000],
           body_format: :binary
         ) do
      {:ok, {{_, code, _}, _, resp}} when code in 200..299 ->
        {:ok, Jason.decode!(resp)}

      {:ok, {{_, code, _}, _, resp}} ->
        case Jason.decode(resp) do
          {:ok, %{"error" => e} = m} -> {:error, m["hop"] || "checkout", "checkout #{code}: #{e}"}
          _ -> {:error, "checkout", "checkout #{code}"}
        end

      {:error, {:failed_connect, _}} when retries > 0 ->
        Process.sleep(200)
        post(url, body, retries - 1)

      {:error, reason} ->
        {:error, "checkout", "checkout: #{inspect(reason, limit: 5)}"}
    end
  end

  defp degraded(reason) do
    {:ok, signal} =
      HealCore.Signal.new(
        patient: "orders",
        kind: :vital,
        source: "dependency_degraded",
        subject: "checkout",
        severity: :warning,
        data: %{reason: String.slice(reason, 0, 200)}
      )

    HealProbe.Collector.push(signal)
  end

  @impl true
  def init(url) do
    :persistent_term.put({__MODULE__, :url}, url)

    if url == nil,
      do: :persistent_term.put({__MODULE__, :checked}, true),
      else: send(self(), :check)

    {:ok, System.monotonic_time(:millisecond)}
  end

  @impl true
  def handle_info(:check, started) do
    url = :persistent_term.get({__MODULE__, :url})

    case :httpc.request(:get, {String.to_charlist(url <> "/healthz"), []}, [timeout: 1_000], []) do
      {:ok, {{_, 200, _}, _, _}} ->
        :persistent_term.put({__MODULE__, :reached}, true)
        :persistent_term.put({__MODULE__, :checked}, true)
        Logger.info("checkout at #{url}: flow mode")
        {:noreply, started}

      _ ->
        if System.monotonic_time(:millisecond) - started > 10_000 and not checked?() do
          :persistent_term.put({__MODULE__, :checked}, true)
          Logger.info("checkout at #{url} not answering: standalone until it does")
        end

        Process.send_after(self(), :check, 2_000)
        {:noreply, started}
    end
  end
end
