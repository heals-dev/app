defmodule HealProtocol.ConvertTest do
  use ExUnit.Case, async: true

  alias HealCore.Signal
  alias HealProtocol.{Convert, Envelope, JSON}
  alias Heals.V1

  defmodule Restart do
    @moduledoc false
    @behaviour HealCore.Remedy
    def describe,
      do: %{
        name: :restart_child,
        domain: :app,
        level: 1,
        reversibility: :forward_only,
        blast_radius: :subtree,
        description: "Restart one child."
      }

    def validate(p), do: {:ok, p}
    def apply(_), do: {:ok, nil}
    def rollback(_), do: {:error, :forward_only}
  end

  setup do
    {:ok, s} =
      Signal.new(%{
        patient: :patient_zero,
        kind: :supervisor_gave_up,
        source: PatientZero.Orders.Supervisor,
        subject: "orders",
        severity: :error,
        at: ~U[2026-12-10 12:00:00.123456Z],
        data: %{restarts: 3, reason: :shutdown, nested: %{ok: true, list: [1, "a", nil]}}
      })

    %{signal: s}
  end

  test "a signal round-trips through the wire, encoded and decoded", %{signal: s} do
    wire = Convert.signal_to_wire(s)
    assert wire.type == "heals.signal.supervisor_gave_up"
    assert wire.severity == :SEVERITY_ERROR
    assert wire.fingerprint == Signal.fingerprint(s)

    decoded = wire |> V1.Signal.encode() |> V1.Signal.decode()
    assert {:ok, back} = Convert.signal_from_wire(decoded)

    assert back.id == s.id
    assert back.at == s.at
    assert back.kind == :supervisor_gave_up
    assert back.patient == "patient_zero"
    assert back.source == "Elixir.PatientZero.Orders.Supervisor"

    assert back.data == %{
             "restarts" => 3.0,
             "reason" => "shutdown",
             "nested" => %{"ok" => true, "list" => [1.0, "a", nil]}
           }

    # The language-neutral rule: the healer gets the same fingerprint back.
    assert Signal.fingerprint(back) == Signal.fingerprint(s)
  end

  test "a missing subject stays missing", %{signal: s} do
    {:ok, back} =
      s |> Map.put(:subject, nil) |> Convert.signal_to_wire() |> Convert.signal_from_wire()

    assert back.subject == nil
  end

  test "unknown types, severities and missing times are refused, not guessed", %{signal: s} do
    wire = Convert.signal_to_wire(s)

    assert {:error, {:invalid, :type, "heals.signal.weather"}} =
             Convert.signal_from_wire(%{wire | type: "heals.signal.weather"})

    assert {:error, {:invalid, :severity, :SEVERITY_UNSPECIFIED}} =
             Convert.signal_from_wire(%{wire | severity: :SEVERITY_UNSPECIFIED})

    # An enum value this side doesn't know decodes as an integer: refused.
    unknown = V1.Signal.decode(V1.Signal.encode(wire) <> <<64, 99>>)
    assert unknown.severity == 99
    assert {:error, {:invalid, :severity, 99}} = Convert.signal_from_wire(unknown)

    assert {:error, {:invalid, :time, nil}} = Convert.signal_from_wire(%{wire | time: nil})
    assert {:error, {:invalid, :patient, ""}} = Convert.signal_from_wire(%{wire | patient: ""})
  end

  test "a remedy descriptor round-trips, and its name stays a string" do
    {:ok, d} = HealCore.Remedy.descriptor(Restart)
    wire = Convert.descriptor_to_wire(d, ~s({"type":"object"}))
    decoded = wire |> V1.RemedyDescriptor.encode() |> V1.RemedyDescriptor.decode()

    assert {:ok, back} = Convert.descriptor_from_wire(decoded)
    assert back.name == "restart_child"
    assert Map.drop(back, [:name, :params_schema]) == Map.drop(d, [:name])
    assert back.params_schema == ~s({"type":"object"})
  end

  test "bad descriptors are refused with the field named" do
    {:ok, d} = HealCore.Remedy.descriptor(Restart)
    wire = Convert.descriptor_to_wire(d)

    assert {:error, {:invalid, :domain, :DOMAIN_UNSPECIFIED}} =
             Convert.descriptor_from_wire(%{wire | domain: :DOMAIN_UNSPECIFIED})

    assert {:error, {:invalid, :level, 7}} = Convert.descriptor_from_wire(%{wire | level: 7})
    assert {:error, {:invalid, :name, ""}} = Convert.descriptor_from_wire(%{wire | name: ""})

    assert {:error, {:invalid, :description, ""}} =
             Convert.descriptor_from_wire(%{wire | description: ""})

    assert {:error, {:invalid, :reversibility, _}} =
             Convert.descriptor_from_wire(%{wire | reversibility: :REVERSIBILITY_UNSPECIFIED})

    assert {:error, {:invalid, :blast_radius, _}} =
             Convert.descriptor_from_wire(%{wire | blast_radius: :BLAST_RADIUS_UNSPECIFIED})

    # Enum values this side doesn't know decode as integers: refused.
    for {field, tag} <- [domain: 16, reversibility: 32, blast_radius: 40] do
      unknown = V1.RemedyDescriptor.decode(V1.RemedyDescriptor.encode(wire) <> <<tag, 99>>)
      assert Map.fetch!(unknown, field) == 99
      assert {:error, {:invalid, ^field, 99}} = Convert.descriptor_from_wire(unknown)
    end
  end

  test "JSON structs carry every JSON type" do
    term = %{"s" => "x", "n" => 1.5, "b" => false, "z" => nil, "l" => [true, %{"k" => "v"}]}
    assert term |> JSON.to_struct() |> JSON.from_struct() == term
    assert JSON.from_struct(nil) == %{}

    assert JSON.from_struct(%Google.Protobuf.Struct{
             fields: %{"x" => %Google.Protobuf.Value{kind: nil}}
           }) == %{"x" => nil}
  end

  defp pin(keypair), do: %{algorithm: keypair.algorithm, public: keypair.public}

  test "envelopes verify only with the pinned key, and only untampered" do
    keys = Envelope.generate_keypair()
    other = Envelope.generate_keypair()
    step = %V1.TreatmentStep{treatment_id: "t", patient: "p", remedy: "r", nonce: "n"}
    env = Envelope.sign(step, "k1", keys)

    assert env.algorithm == "ml-dsa-87"
    assert {:ok, ^step} = Envelope.verify(env, %{"k1" => pin(keys)})
    assert {:error, :bad_signature} = Envelope.verify(env, %{"k1" => pin(other)})
    assert {:error, :bad_signature} = Envelope.verify(env, %{"k2" => pin(keys)})

    assert {:error, :bad_signature} =
             Envelope.verify(%{env | signature: "short"}, %{"k1" => pin(keys)})

    assert {:error, :bad_signature} =
             Envelope.verify(%{env | payload: env.payload <> "x"}, %{"k1" => pin(keys)})

    assert {:error, :bad_signature} = Envelope.verify(:not_an_envelope, %{})
  end

  test "every algorithm signs and verifies; Ed25519 only when allowed" do
    step = %V1.TreatmentStep{treatment_id: "t", patient: "p", remedy: "r", nonce: "n"}

    for alg <- [:ml_dsa_87, :ecdsa_p384_sha384, :ed25519] do
      keys = Envelope.generate_keypair(alg)
      env = Envelope.sign(step, "k", keys)
      assert env.algorithm == Envelope.name(alg)
      assert {:ok, ^step} = Envelope.verify(env, %{"k" => pin(keys)}, [alg])
    end

    ed = Envelope.generate_keypair(:ed25519)
    env = Envelope.sign(step, "k", ed)
    assert {:error, :bad_signature} = Envelope.verify(env, %{"k" => pin(ed)})
    assert Envelope.default_allowed() == [:ml_dsa_87, :ecdsa_p384_sha384]
  end

  test "an envelope can't claim a different algorithm than its pinned key" do
    keys = Envelope.generate_keypair(:ml_dsa_87)
    env = Envelope.sign(%V1.TreatmentStep{patient: "p"}, "k", keys)

    for claimed <- ["ed25519", "ecdsa-p384-sha384", "rsa-1024", ""] do
      assert {:error, :bad_signature} =
               Envelope.verify(%{env | algorithm: claimed}, %{"k" => pin(keys)})
    end
  end

  test "a validly signed payload that isn't a step is still a bad signature" do
    keys = Envelope.generate_keypair(:ecdsa_p384_sha384)
    junk = <<255, 255, 255>>

    env = %V1.SignedEnvelope{
      payload: junk,
      key_id: "k",
      algorithm: "ecdsa-p384-sha384",
      signature: :crypto.sign(:ecdsa, :sha384, junk, [keys.private, :secp384r1])
    }

    assert {:error, :bad_signature} = Envelope.verify(env, %{"k" => pin(keys)})
  end

  test "at_least? compares major.minor within the major version" do
    assert HealProtocol.at_least?("1.4", {1, 4})
    assert HealProtocol.at_least?("1.10", {1, 4})
    assert HealProtocol.at_least?("1.4.2", {1, 4})
    refute HealProtocol.at_least?("1.3", {1, 4})
    refute HealProtocol.at_least?("2.5", {1, 4})
    refute HealProtocol.at_least?("", {1, 4})
    refute HealProtocol.at_least?("x.y", {1, 4})
  end

  test "protocol version compatibility is by major version" do
    assert HealProtocol.version() == "1.4"
    assert HealProtocol.compatible?("1.0")
    assert HealProtocol.compatible?("1.7")
    refute HealProtocol.compatible?("2.0")
    refute HealProtocol.compatible?("")
    assert HealProtocol.serves?("1.3")
    assert HealProtocol.serves?("1.3.1")
    assert HealProtocol.serves?("1.9")
    refute HealProtocol.serves?("1.2")
    refute HealProtocol.serves?("1.0")
    refute HealProtocol.serves?("1")
    refute HealProtocol.serves?("2.0")
    refute HealProtocol.serves?("")
    refute HealProtocol.serves?("one.three")
    refute HealProtocol.serves?("+1.3")
  end

  test "a peer's protocol version is bounded before it is split or parsed" do
    # Megabytes of digits or dots: refused at once, never parsed as a bignum.
    for huge <- [
          "1." <> String.duplicate("9", 2_000_000),
          String.duplicate("9", 2_000_000) <> ".3",
          String.duplicate(".", 2_000_000)
        ] do
      {us, false} = :timer.tc(fn -> HealProtocol.serves?(huge) end)
      assert us < 50_000
    end

    refute HealProtocol.serves?("1.1234567")
    assert HealProtocol.serves?("1.123456")
    refute HealProtocol.serves?("1.3." <> String.duplicate("0", 40))
  end

  test "rejection reasons map to wire enums" do
    assert HealProtocol.Admission.to_wire(:bad_signature) == :REJECT_REASON_BAD_SIGNATURE
    assert HealProtocol.Admission.to_wire(:invalid_params) == :REJECT_REASON_INVALID_PARAMS
  end

  test "a step whose expiry is missing is never admitted" do
    keys = Envelope.generate_keypair()

    env =
      Envelope.sign(%V1.TreatmentStep{patient: "p", remedy: "r", nonce: "n"}, "k", keys)

    ctx = %{
      keys: %{"k" => pin(keys)},
      patient: "p",
      now: DateTime.utc_now(),
      seen_nonce?: fn _ -> false end,
      registered?: fn _ -> true end,
      kill_switch?: false,
      within_limits?: fn _ -> true end,
      validate: fn _ -> :ok end
    }

    assert {:reject, :expired} = HealProtocol.Admission.admit(env, ctx)
  end

  test "the TLS profile: TLS 1.3, one AES-256 suite, hybrid post-quantum group first" do
    opts = HealProtocol.TLS.ssl_opts()
    assert opts[:versions] == [:"tlsv1.3"]
    assert [%{cipher: :aes_256_gcm, prf: :sha384}] = HealProtocol.TLS.ciphers()
    assert [:secp384r1mlkem1024, :mlkem1024, :secp384r1] = HealProtocol.TLS.groups()
    assert [:secp384r1mlkem1024] = HealProtocol.TLS.probe_ssl_opts()[:supported_groups]
    assert :ecdsa_secp384r1_sha384 in opts[:signature_algs]
  end
end
