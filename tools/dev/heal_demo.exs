# Run by tools/dev/heal-demo.sh inside patient zero: waits for the probe link,
# injects the crash loop, and prints whether the orders subtree is up.

wait = fn wait, n -> if HealProbe.Link.status().status == :ready or n == 0, do: :ok, else: (Process.sleep(200); wait.(wait, n - 1)) end
wait.(wait, 100)
IO.puts("#{Time.utc_now() |> Time.truncate(:second)} probe: #{inspect(HealProbe.Link.status().status)}; injecting the crash loop")
PatientZero.Faults.inject(:crash_loop)
orders = fn -> if Process.whereis(PatientZero.Orders.Supervisor), do: "running", else: "DOWN" end

for _ <- 1..25 do
  Process.sleep(2_000)
  IO.puts("#{Time.utc_now() |> Time.truncate(:second)} orders subtree: #{orders.()}")
end
