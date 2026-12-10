// Cross-language check of the shared vectors: Go must compute the same
// fingerprints and accept exactly the signatures that Elixir produced.
// The full admission order is checked by each SDK's own conformance runner.
package conformance

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"strings"
	"testing"

	afaikv1 "github.com/interposed/afaik/protocol/gen/go/afaik/v1"
	"google.golang.org/protobuf/proto"
)

type vectors struct {
	KeyID        string `json:"key_id"`
	PublicKeyHex string `json:"public_key_hex"`
	Fingerprints []struct {
		Patient, Kind, Source, Subject, Fingerprint string
	} `json:"fingerprints"`
	Admission []struct {
		Name        string `json:"name"`
		EnvelopeB64 string `json:"envelope_b64"`
		Expect      string `json:"expect"`
	} `json:"admission"`
}

func load(t *testing.T) vectors {
	t.Helper()
	raw, err := os.ReadFile("vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v vectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

// Fingerprint is the protocol's language-neutral rule (docs/14-protocol.md).
func Fingerprint(patient, kind, source, subject string) string {
	sum := sha256.Sum256([]byte(strings.Join([]string{patient, kind, source, subject}, "\x1f")))
	return hex.EncodeToString(sum[:])[:16]
}

func TestFingerprints(t *testing.T) {
	for _, f := range load(t).Fingerprints {
		if got := Fingerprint(f.Patient, f.Kind, f.Source, f.Subject); got != f.Fingerprint {
			t.Errorf("%s/%s: got %s, want %s", f.Patient, f.Source, got, f.Fingerprint)
		}
	}
}

func TestSignatures(t *testing.T) {
	v := load(t)
	pub, err := hex.DecodeString(v.PublicKeyHex)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range v.Admission {
		raw, err := base64.StdEncoding.DecodeString(c.EnvelopeB64)
		if err != nil {
			t.Fatalf("%s: %v", c.Name, err)
		}
		var env afaikv1.SignedEnvelope
		if err := proto.Unmarshal(raw, &env); err != nil {
			t.Fatalf("%s: %v", c.Name, err)
		}
		valid := env.GetKeyId() == v.KeyID && ed25519.Verify(ed25519.PublicKey(pub), env.GetPayload(), env.GetSignature())
		if valid {
			var step afaikv1.TreatmentStep
			if err := proto.Unmarshal(env.GetPayload(), &step); err != nil {
				valid = false
			}
		}
		if wantValid := c.Expect != "bad_signature"; valid != wantValid {
			t.Errorf("%s: signature valid=%v, vector expects %q", c.Name, valid, c.Expect)
		}
	}
}
