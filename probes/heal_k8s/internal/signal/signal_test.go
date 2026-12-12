package signal

import (
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	"github.com/heals-dev/app/protocol/fingerprint"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
)

func TestToWire(t *testing.T) {
	at := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	s := detect.Symptom{
		Patient: "checkout", Namespace: "shop", Kind: "crash", Source: "deployment/checkout",
		Subject: "container/app", Severity: "error", Reason: "OOMKilled", At: at,
		Data: map[string]any{"restart_count": int32(3), "exit_code": int64(137), "n": 2, "oom": true},
	}

	w, err := ToWire(s)
	if err != nil {
		t.Fatal(err)
	}
	if w.GetType() != "heals.signal.crash" || w.GetSeverity() != healsv1.Severity_SEVERITY_ERROR {
		t.Errorf("type/severity: %v %v", w.GetType(), w.GetSeverity())
	}
	if w.GetPatient() != "checkout" || w.GetSource() != "deployment/checkout" || w.GetSubject() != "container/app" {
		t.Errorf("names: %+v", w)
	}
	if !w.GetTime().AsTime().Equal(at) {
		t.Errorf("time: %v", w.GetTime().AsTime())
	}
	if w.GetFingerprint() != fingerprint.Of("checkout", "crash", "deployment/checkout", "container/app") {
		t.Errorf("fingerprint does not follow the shared rule")
	}
	if len(w.GetId()) != 32 {
		t.Errorf("id: %q", w.GetId())
	}

	d := w.GetData().AsMap()
	want := map[string]any{"namespace": "shop", "reason": "OOMKilled", "restart_count": 3.0, "exit_code": 137.0, "n": 2.0, "oom": true}
	for k, v := range want {
		if d[k] != v {
			t.Errorf("data[%s] = %v, want %v", k, d[k], v)
		}
	}

	again, _ := ToWire(s)
	if again.GetId() == w.GetId() {
		t.Errorf("ids must be unique")
	}
}

func TestToWireRefusesUnknownSeverity(t *testing.T) {
	if _, err := ToWire(detect.Symptom{Severity: "catastrophic"}); err == nil {
		t.Fatal("want an error")
	}
}

func TestToWireRefusesDataStructCantHold(t *testing.T) {
	_, err := ToWire(detect.Symptom{Severity: "info", Data: map[string]any{"ch": make(chan int)}})
	if err == nil {
		t.Fatal("want an error")
	}
}

// A string the pod's creator writes without a length limit (an image name)
// is cut, on a rune boundary, before it can fill the link's buffer.
func TestToWireCutsLongDataStrings(t *testing.T) {
	long := strings.Repeat("a", MaxDataString-1) + "é" + strings.Repeat("b", 60_000)
	s := detect.Symptom{Patient: "p", Namespace: "ns", Kind: "vital", Severity: "error",
		Reason: "InvalidImageName", Data: map[string]any{"image": long}}
	w, err := ToWire(s)
	if err != nil {
		t.Fatal(err)
	}
	got := w.GetData().GetFields()["image"].GetStringValue()
	if len(got) != MaxDataString-1 || !utf8.ValidString(got) {
		t.Errorf("image kept %d bytes, valid %v", len(got), utf8.ValidString(got))
	}
}
