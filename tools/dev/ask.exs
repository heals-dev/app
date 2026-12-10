# Starts the healer, waits for a patient's probe, and asks it read-only questions.
#   tools/dev/ask.sh [patient]        (default: patient_zero)
patient = System.get_env("PATIENT", "patient_zero")
:logger.set_handler_config(:default, :level, :none)

wait = fn f, n ->
  cond do
    Registry.lookup(Healer.SessionRegistry, patient) != [] -> :ok
    n == 0 -> raise "no probe for #{patient} connected within 30 s"
    true -> (Process.sleep(200); f.(f, n - 1))
  end
end

wait.(wait, 150)
show = fn label, result -> IO.puts("\n== #{label}\n" <> Jason.encode!(elem(result, 1), pretty: true)) end

show.("vm", Healer.Introspect.query(patient, "vm"))
show.("top 3 processes by mailbox", Healer.Introspect.query(patient, "top_processes", %{"by" => "message_queue_len", "limit" => 3}))

if patient == "patient_zero" do
  show.("supervision tree", Healer.Introspect.query(patient, "supervision_tree", %{"supervisor" => "Elixir.PatientZero.Supervisor"}))
end
