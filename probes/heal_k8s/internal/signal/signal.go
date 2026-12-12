// Package signal turns symptoms into protocol signals.
package signal

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"unicode/utf8"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	"github.com/heals-dev/app/protocol/fingerprint"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/protobuf/types/known/structpb"
	"google.golang.org/protobuf/types/known/timestamppb"
)

var severities = map[string]healsv1.Severity{
	"debug":    healsv1.Severity_SEVERITY_DEBUG,
	"info":     healsv1.Severity_SEVERITY_INFO,
	"warning":  healsv1.Severity_SEVERITY_WARNING,
	"error":    healsv1.Severity_SEVERITY_ERROR,
	"critical": healsv1.Severity_SEVERITY_CRITICAL,
}

// MaxDataString is how many bytes of a string in a signal's data are kept:
// some come from fields the pod's creator writes with no length limit (a
// container's image), and a few large signals must not fill the link's
// buffer.
const MaxDataString = 1024

// ToWire converts a symptom. The namespace and reason travel in data, and
// every string in data is cut to MaxDataString bytes.
func ToWire(s detect.Symptom) (*healsv1.Signal, error) {
	sev, ok := severities[s.Severity]
	if !ok {
		return nil, fmt.Errorf("unknown severity %q", s.Severity)
	}

	fields := map[string]any{"namespace": s.Namespace, "reason": s.Reason}
	for k, v := range s.Data {
		fields[k] = normalize(v)
	}
	for k, v := range fields {
		if str, ok := v.(string); ok {
			fields[k] = cut(str)
		}
	}
	data, err := structpb.NewStruct(fields)
	if err != nil {
		return nil, fmt.Errorf("signal data: %w", err)
	}

	return &healsv1.Signal{
		Id:          newID(),
		Source:      s.Source,
		Type:        "heals.signal." + s.Kind,
		Subject:     s.Subject,
		Time:        timestamppb.New(s.At),
		Data:        data,
		Patient:     s.Patient,
		Severity:    sev,
		Fingerprint: fingerprint.Of(s.Patient, s.Kind, s.Source, s.Subject),
	}, nil
}

// structpb only takes JSON-like values.
func normalize(v any) any {
	switch n := v.(type) {
	case int32:
		return float64(n)
	case int64:
		return float64(n)
	case int:
		return float64(n)
	default:
		return v
	}
}

// cut keeps at most MaxDataString bytes of s, on a rune boundary.
func cut(s string) string {
	if len(s) <= MaxDataString {
		return s
	}
	n := MaxDataString
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

func newID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}
