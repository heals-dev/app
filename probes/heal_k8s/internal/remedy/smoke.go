package remedy

import (
	"context"
	"errors"
	"fmt"
	"log/slog"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
)

// SmokeNoop does nothing, for `heals doctor --smoke`: a real heal, end to
// end (signal, incident, a signed step applied here, verified, kept), that
// changes nothing in the cluster. The same descriptor as the BEAM probe's
// HealProbe.Remedy.SmokeNoop: level 0, reversible, no params, and its undo
// does nothing either. The healer proposes it only through its built-in
// heals/smoke runbook, which only its own smoke signal triggers. Offered only
// with WithSmoke (heal-k8s --offer-smoke).
type SmokeNoop struct {
	ps  patients.Set
	log *slog.Logger
}

// smokeUndo is SmokeNoop's undo: nothing to put back.
type smokeUndo struct{ patient string }

// WithSmoke offers smoke_noop (heal-k8s --offer-smoke); log gets its one
// line per apply and undo (nil: slog's default).
func WithSmoke(on bool, log *slog.Logger) Option {
	return func(o *options) { o.smoke, o.smokeLog = on, log }
}

func (s *SmokeNoop) Describe() *healsv1.RemedyDescriptor {
	return &healsv1.RemedyDescriptor{
		Name: "smoke_noop", Domain: healsv1.Domain_DOMAIN_OPS, Level: 0,
		Reversibility: healsv1.Reversibility_REVERSIBILITY_REVERSIBLE,
		BlastRadius:   healsv1.BlastRadius_BLAST_RADIUS_PROCESS,
		Description:   "Do nothing: the heals doctor --smoke heal. Changes nothing.",
	}
}

// Validate takes no params, and only a patient heal-k8s is configured for.
func (s *SmokeNoop) Validate(_ context.Context, patient string, params map[string]any) (Target, error) {
	if len(params) != 0 {
		return Target{}, errors.New("smoke_noop takes no params")
	}
	if !s.ps.Known(patient) {
		return Target{}, fmt.Errorf("patient %q is not configured", patient)
	}
	return Target{Patient: patient}, nil
}

func (s *SmokeNoop) Apply(_ context.Context, t Target) (Undo, error) {
	s.logger().Info("smoke_noop applied (heals doctor --smoke); nothing changed", "patient", t.Patient)
	return smokeUndo{patient: t.Patient}, nil
}

func (s *SmokeNoop) Rollback(_ context.Context, u Undo) error {
	undo, ok := u.(smokeUndo)
	if !ok {
		return errors.New("not a smoke_noop undo")
	}
	s.logger().Info("smoke_noop undone; nothing changed", "patient", undo.patient)
	return nil
}

func (s *SmokeNoop) logger() *slog.Logger {
	if s.log == nil {
		return slog.Default()
	}
	return s.log
}
