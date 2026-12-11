# Run by tools/dev/contract-demo.sh inside patient zero: waits for the probe
# link, makes the payment gateway slow, and prints what the patient sees every
# 3 s (charges, their p95 latency, timeouts, the circuit) until the healer has
# opened the circuit and its settle window has passed.

defmodule ContractDemo do
  @moduledoc false
  def charge(_event, %{duration: d}, meta, _config) do
    ms = System.convert_time_unit(d, :native, :microsecond) / 1000
    Agent.update(:demo_charges, &[{ms, meta.result} | &1])
  end
end

{:ok, _} = Agent.start_link(fn -> [] end, name: :demo_charges)
:telemetry.attach(:contract_demo, [:patient_zero, :payment, :charge], &ContractDemo.charge/4, nil)

now = fn -> Time.utc_now() |> Time.truncate(:second) end

wait = fn wait, n ->
  if HealProbe.Link.status().status == :ready or n == 0,
    do: :ok,
    else: (Process.sleep(200); wait.(wait, n - 1))
end

wait.(wait, 100)

report = fn ->
  charges = Agent.get_and_update(:demo_charges, &{&1, []})
  sorted = charges |> Enum.map(&elem(&1, 0)) |> Enum.sort()
  p95 = if sorted == [], do: 0, else: Enum.at(sorted, max(ceil(0.95 * length(sorted)) - 1, 0))
  timeouts = Enum.count(charges, &(elem(&1, 1) == :timeout))
  circuit = if PatientZero.Payments.circuit_open?(), do: "open", else: "closed"

  IO.puts(
    "#{now.()} charges #{length(charges)}, p95 #{:erlang.float_to_binary(p95 / 1, decimals: 1)} ms, " <>
      "timeouts #{timeouts}, circuit #{circuit}"
  )
end

IO.puts("#{now.()} probe: #{inspect(HealProbe.Link.status().status)}; 6 s of normal traffic")
for _ <- 1..2, do: (Process.sleep(3_000); report.())

IO.puts("#{now.()} injecting :slow_dependency (the gateway takes 1 s; charges time out at 300 ms)")
PatientZero.Faults.inject(:slow_dependency)

# Until the circuit has been open for 50 s (grace 10 s + settle 30 s, and
# the healer's verdict), or 3 minutes at most.
Enum.reduce_while(1..60, nil, fn _, opened ->
  Process.sleep(3_000)
  report.()
  opened = opened || (PatientZero.Payments.circuit_open?() && System.monotonic_time(:second))

  if opened && System.monotonic_time(:second) - opened >= 50,
    do: {:halt, opened},
    else: {:cont, opened}
end)

IO.puts("#{now.()} done; the fault is still on, the circuit #{if PatientZero.Payments.circuit_open?(), do: "open", else: "closed"}")
