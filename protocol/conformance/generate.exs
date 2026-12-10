# Regenerates protocol/conformance/vectors.json.
#
#   cd libs/heal_protocol && mix run ../../protocol/conformance/generate.exs
#
# The key below is derived from a public, fixed seed. It is for test vectors
# only and must never sign a real treatment.

alias Afaik.V1.TreatmentStep
alias HealProtocol.{Convert, Envelope}

seed = :crypto.hash(:sha256, "afaik conformance test key - never use for real treatments")
keys = Envelope.keypair_from_seed(seed)
key_id = "conformance-test"
now = ~U[2026-12-10 12:00:00Z]
hex = &Base.encode16(&1, case: :lower)

step = fn overrides ->
  struct!(
    TreatmentStep,
    Map.merge(
      %{
        treatment_id: "tr-1",
        step_index: 0,
        patient: "checkout",
        action: :ACTION_APPLY,
        remedy: "quarantine_message",
        params: HealProtocol.JSON.to_struct(%{}),
        undo_ref: "",
        issued_at: Convert.timestamp(DateTime.add(now, -5)),
        expires_at: Convert.timestamp(DateTime.add(now, 60)),
        nonce: :crypto.hash(:md5, "nonce-1")
      },
      overrides
    )
  )
end

sign = fn s -> Envelope.sign(s, key_id, keys.private) end
b64 = fn env -> env |> Afaik.V1.SignedEnvelope.encode() |> Base.encode64() end

base_ctx = %{
  "patient" => "checkout",
  "now" => DateTime.to_iso8601(now),
  "seen_nonces_hex" => [],
  "registered" => ["quarantine_message", "restart_pod"],
  "kill_switch" => false,
  "within_limits" => true,
  "valid_params" => true
}

good = sign.(step.(%{}))
tampered = %{good | payload: good.payload <> <<0>>}
unknown_key = %{good | key_id: "someone-else"}

cases = [
  {"admitted", good, %{}, "ok"},
  {"tampered payload", tampered, %{}, "bad_signature"},
  {"unknown key id", unknown_key, %{}, "bad_signature"},
  {"bad signature wins over every other failure", tampered,
   %{"patient" => "other", "kill_switch" => true, "valid_params" => false}, "bad_signature"},
  {"wrong patient", good, %{"patient" => "payments"}, "patient_mismatch"},
  {"wrong patient wins over expiry", sign.(step.(%{expires_at: Convert.timestamp(DateTime.add(now, -120))})),
   %{"patient" => "payments"}, "patient_mismatch"},
  {"expired", sign.(step.(%{expires_at: Convert.timestamp(DateTime.add(now, -120))})), %{}, "expired"},
  {"expired within the 30 s skew is still admitted",
   sign.(step.(%{expires_at: Convert.timestamp(DateTime.add(now, -10))})), %{}, "ok"},
  {"replayed nonce", good, %{"seen_nonces_hex" => [hex.(:crypto.hash(:md5, "nonce-1"))]}, "replay"},
  {"remedy not registered", sign.(step.(%{remedy: "drop_database"})), %{}, "unknown_remedy"},
  {"kill switch on", good, %{"kill_switch" => true}, "kill_switch"},
  {"over local limits", good, %{"within_limits" => false}, "rate_limited"},
  {"remedy rejects its params", good, %{"valid_params" => false}, "invalid_params"}
]

fingerprints =
  for {p, k, s, sub} <- [
        {"checkout", "crash", "pod/checkout-7f9", "order-1"},
        {"checkout", "crash", "pod/checkout-7f9", ""},
        {"patient_zero", "supervisor_gave_up", "Elixir.PatientZero.Orders.Supervisor", ""},
        {"payments", "vital", "db_pool", "primary"}
      ] do
    {:ok, sig} = HealCore.Signal.new(%{patient: p, kind: String.to_existing_atom(k), source: s, subject: if(sub == "", do: nil, else: sub)})
    %{"patient" => p, "kind" => k, "source" => s, "subject" => sub, "fingerprint" => HealCore.Signal.fingerprint(sig)}
  end

vectors = %{
  "about" =>
    "AFAIK probe protocol v1 conformance vectors. The key is derived from a public seed: test use only.",
  "key_id" => key_id,
  "public_key_hex" => hex.(keys.public),
  "fingerprints" => fingerprints,
  "admission_order" => Enum.map(HealProtocol.Admission.order(), &Atom.to_string/1),
  "admission" =>
    for {name, env, ctx, expect} <- cases do
      %{"name" => name, "envelope_b64" => b64.(env), "context" => Map.merge(base_ctx, ctx), "expect" => expect}
    end
}

path = Path.join(__DIR__, "vectors.json")
File.write!(path, Jason.encode!(vectors, pretty: true) <> "\n")
IO.puts("wrote #{path} (#{length(cases)} admission cases, #{length(fingerprints)} fingerprints)")
