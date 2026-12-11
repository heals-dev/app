# Regenerates protocol/conformance/vectors.json.
#
#   cd libs/heal_protocol && mix run ../../protocol/conformance/generate.exs
#
# The keys are generated fresh for test vectors only and must never sign a
# real treatment. ML-DSA signing is randomized, so regenerating changes the
# file; that's expected.

alias Heals.V1.TreatmentStep
alias HealProtocol.{Convert, Envelope}

keys = %{
  "mldsa-test" => Envelope.generate_keypair(:ml_dsa_87),
  "ecdsa-test" => Envelope.generate_keypair(:ecdsa_p384_sha384),
  "ed25519-test" => Envelope.generate_keypair(:ed25519)
}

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
        nonce: :crypto.hash(:md5, "nonce-1"),
        session_id: "sess-1"
      },
      overrides
    )
  )
end

sign = fn s, key_id -> Envelope.sign(s, key_id, keys[key_id]) end
b64 = fn env -> env |> Heals.V1.SignedEnvelope.encode() |> Base.encode64() end

base_ctx = %{
  "patient" => "checkout",
  "now" => DateTime.to_iso8601(now),
  "store_started_at" => DateTime.to_iso8601(DateTime.add(now, -3600)),
  "session_id" => "sess-1",
  "seen_nonces_hex" => [],
  "registered" => ["quarantine_message", "restart_pod"],
  "kill_switch" => false,
  "within_limits" => true,
  "valid_params" => true,
  "allowed_algorithms" => ["ml-dsa-87", "ecdsa-p384-sha384"]
}

good = sign.(step.(%{}), "mldsa-test")
tampered = %{good | payload: good.payload <> <<0>>}
unknown_key = %{good | key_id: "someone-else"}
# A valid ML-DSA signature, relabelled: the pinned key says ml-dsa-87.
relabelled = %{good | algorithm: "ed25519"}

# {name, envelope, context overrides, expected admission, signature valid?}
cases = [
  {"admitted with ML-DSA-87", good, %{}, "ok", true},
  {"admitted with ECDSA P-384", sign.(step.(%{}), "ecdsa-test"), %{}, "ok", true},
  {"Ed25519 is refused by default", sign.(step.(%{}), "ed25519-test"), %{}, "bad_signature", true},
  {"Ed25519 is admitted only when explicitly allowed", sign.(step.(%{}), "ed25519-test"),
   %{"allowed_algorithms" => ["ml-dsa-87", "ed25519"]}, "ok", true},
  {"an envelope claiming another algorithm than its pinned key", relabelled, %{}, "bad_signature", false},
  {"tampered payload", tampered, %{}, "bad_signature", false},
  {"unknown key id", unknown_key, %{}, "bad_signature", false},
  {"bad signature wins over every other failure", tampered,
   %{"patient" => "other", "kill_switch" => true, "valid_params" => false}, "bad_signature", false},
  {"wrong patient", good, %{"patient" => "payments"}, "patient_mismatch", true},
  {"wrong patient wins over expiry",
   sign.(step.(%{expires_at: Convert.timestamp(DateTime.add(now, -120))}), "mldsa-test"),
   %{"patient" => "payments"}, "patient_mismatch", true},
  {"expired", sign.(step.(%{expires_at: Convert.timestamp(DateTime.add(now, -120))}), "mldsa-test"), %{},
   "expired", true},
  {"expired within the 30 s skew is still admitted",
   sign.(step.(%{expires_at: Convert.timestamp(DateTime.add(now, -10))}), "mldsa-test"), %{}, "ok", true},
  {"issued in the future, past the skew",
   sign.(step.(%{issued_at: Convert.timestamp(DateTime.add(now, 120)), expires_at: Convert.timestamp(DateTime.add(now, 180))}), "mldsa-test"),
   %{}, "expired", true},
  {"issued in the future within the skew is still admitted",
   sign.(step.(%{issued_at: Convert.timestamp(DateTime.add(now, 10)), expires_at: Convert.timestamp(DateTime.add(now, 60))}), "mldsa-test"),
   %{}, "ok", true},
  {"valid for longer than 300 s",
   sign.(step.(%{issued_at: Convert.timestamp(DateTime.add(now, -5)), expires_at: Convert.timestamp(DateTime.add(now, 296))}), "mldsa-test"),
   %{}, "expired", true},
  {"valid for exactly 300 s is admitted",
   sign.(step.(%{issued_at: Convert.timestamp(DateTime.add(now, -5)), expires_at: Convert.timestamp(DateTime.add(now, 295))}), "mldsa-test"),
   %{}, "ok", true},
  {"issued before the nonce store started (a restart) is refused",
   sign.(step.(%{issued_at: Convert.timestamp(DateTime.add(now, -60)), expires_at: Convert.timestamp(DateTime.add(now, 60))}), "mldsa-test"),
   %{"store_started_at" => DateTime.to_iso8601(DateTime.add(now, -20))}, "expired", true},
  {"issued 1 s before the nonce store started is refused (no skew: a quick restart can't readmit it)",
   sign.(step.(%{issued_at: Convert.timestamp(DateTime.add(now, -21)), expires_at: Convert.timestamp(DateTime.add(now, 60))}), "mldsa-test"),
   %{"store_started_at" => DateTime.to_iso8601(DateTime.add(now, -20))}, "expired", true},
  {"issued after the nonce store started is admitted",
   sign.(step.(%{issued_at: Convert.timestamp(DateTime.add(now, -19)), expires_at: Convert.timestamp(DateTime.add(now, 60))}), "mldsa-test"),
   %{"store_started_at" => DateTime.to_iso8601(DateTime.add(now, -20))}, "ok", true},
  {"a missing issued_at is refused", sign.(step.(%{issued_at: nil}), "mldsa-test"), %{}, "expired", true},
  {"replayed nonce", good, %{"seen_nonces_hex" => [hex.(:crypto.hash(:md5, "nonce-1"))]}, "replay", true},
  {"a step issued for another session is a replay", sign.(step.(%{session_id: "sess-0"}), "mldsa-test"), %{},
   "replay", true},
  {"a step with no session is a replay", sign.(step.(%{session_id: ""}), "mldsa-test"), %{}, "replay", true},
  {"a probe with no session admits nothing", good, %{"session_id" => ""}, "replay", true},
  # The run-2 finding: a step dated ahead of the probe clock ran, then the
  # probe restarted before that time. The new nonce store started before the
  # step's issued_at, so only the new session stops it.
  {"a future-dated step from before a restart is refused on the new session",
   sign.(step.(%{issued_at: Convert.timestamp(DateTime.add(now, 20)), expires_at: Convert.timestamp(DateTime.add(now, 80))}), "mldsa-test"),
   %{"store_started_at" => DateTime.to_iso8601(DateTime.add(now, -2)), "session_id" => "sess-2"}, "replay", true},
  {"a wrong session wins over a later failure", sign.(step.(%{session_id: "sess-0", remedy: "drop_database"}), "mldsa-test"),
   %{"kill_switch" => true}, "replay", true},
  {"remedy not registered", sign.(step.(%{remedy: "drop_database"}), "mldsa-test"), %{}, "unknown_remedy", true},
  {"kill switch on", good, %{"kill_switch" => true}, "kill_switch", true},
  {"over local limits", good, %{"within_limits" => false}, "rate_limited", true},
  {"remedy rejects its params", good, %{"valid_params" => false}, "invalid_params", true}
]

fingerprints =
  for {p, k, s, sub} <- [
        {"checkout", "crash", "pod/checkout-7f9", "order-1"},
        {"checkout", "crash", "pod/checkout-7f9", ""},
        {"patient_zero", "supervisor_gave_up", "Elixir.PatientZero.Orders.Supervisor", ""},
        {"payments", "vital", "db_pool", "primary"}
      ] do
    {:ok, sig} =
      HealCore.Signal.new(%{patient: p, kind: String.to_existing_atom(k), source: s, subject: if(sub == "", do: nil, else: sub)})

    %{"patient" => p, "kind" => k, "source" => s, "subject" => sub, "fingerprint" => HealCore.Signal.fingerprint(sig)}
  end

vectors = %{
  "about" =>
    "heals probe protocol v1.3 conformance vectors. Keys were generated for these vectors only: test use only.",
  "keys" =>
    for {id, k} <- Enum.sort(keys) do
      %{"key_id" => id, "algorithm" => Envelope.name(k.algorithm), "public_key_hex" => hex.(k.public)}
    end,
  "fingerprints" => fingerprints,
  "admission_order" => Enum.map(HealProtocol.Admission.order(), &Atom.to_string/1),
  "admission" =>
    for {name, env, ctx, expect, valid} <- cases do
      %{
        "name" => name,
        "envelope_b64" => b64.(env),
        "context" => Map.merge(base_ctx, ctx),
        "expect" => expect,
        "signature_valid" => valid,
        # Whether the probe records the step's nonce, so the same envelope is
        # a replay from then on: every outcome past the session check.
        "spends_nonce" => expect == "ok" or HealProtocol.Admission.spends_nonce?(String.to_existing_atom(expect))
      }
    end
}

path = Path.join(__DIR__, "vectors.json")
File.write!(path, Jason.encode!(vectors, pretty: true) <> "\n")
IO.puts("wrote #{path} (#{length(cases)} admission cases, #{length(fingerprints)} fingerprints)")
