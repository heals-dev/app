# Phase 1 demo: break patient zero and watch the healer open incidents.
#   terminal 1: tools/dev/healer.sh
#   terminal 2: tools/dev/see.sh
:logger.set_handler_config(:default, :level, :none)

wait = fn f, n ->
  if HealProbe.Link.status().status == :ready or n == 0, do: n, else: (Process.sleep(200); f.(f, n - 1))
end

if wait.(wait, 75) == 0, do: raise("no healer on 127.0.0.1:7443: start tools/dev/healer.sh")
IO.puts("linked to the healer: #{HealProbe.Link.status().session_id}")

PatientZero.Faults.inject(:crash_loop)
PatientZero.Faults.inject(:slow_dependency)
IO.puts("injected :crash_loop and :slow_dependency; waiting 4 s")
Process.sleep(4_000)
HealProbe.Collector.flush()

IO.puts("probe sent #{HealProbe.Collector.stats().sent} signals")
