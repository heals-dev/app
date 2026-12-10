// Package signal turns symptoms into protocol signals.
package signal

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"

	"github.com/interposed/afaik/probes/heal_k8s/internal/detect"
	"github.com/interposed/afaik/protocol/fingerprint"
	afaikv1 "github.com/interposed/afaik/protocol/gen/go/afaik/v1"
	"google.golang.org/protobuf/types/known/structpb"
	"google.golang.org/protobuf/types/known/timestamppb"
)

var severities = map[string]afaikv1.Severity{
	"debug":    afaikv1.Severity_SEVERITY_DEBUG,
	"info":     afaikv1.Severity_SEVERITY_INFO,
	"warning":  afaikv1.Severity_SEVERITY_WARNING,
	"error":    afaikv1.Severity_SEVERITY_ERROR,
	"critical": afaikv1.Severity_SEVERITY_CRITICAL,
}

// ToWire converts a symptom. The namespace and reason travel in data.
func ToWire(s detect.Symptom) (*afaikv1.Signal, error) {
	sev, ok := severities[s.Severity]
	if !ok {
		return nil, fmt.Errorf("unknown severity %q", s.Severity)
	}

	fields := map[string]any{"namespace": s.Namespace, "reason": s.Reason}
	for k, v := range s.Data {
		fields[k] = normalize(v)
	}
	data, err := structpb.NewStruct(fields)
	if err != nil {
		return nil, fmt.Errorf("signal data: %w", err)
	}

	return &afaikv1.Signal{
		Id:          newID(),
		Source:      s.Source,
		Type:        "afaik.signal." + s.Kind,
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

func newID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}
