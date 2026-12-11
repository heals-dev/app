// Package treat runs signed treatment steps from the healer in heal-k8s:
// the admission checks (protocol/admission, the same order and vectors as
// the BEAM probe), then the remedy with a deadline. Undo data stays here,
// behind an opaque undo_ref. One executor serves every patient's link.
package treat

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/remedy"
	"github.com/heals-dev/app/protocol/admission"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/protobuf/proto"
)

// Config for the executor.
type Config struct {
	Keys         map[string]admission.Key // pinned healer keys; none means nothing runs
	Remedies     map[string]remedy.Remedy
	KillSwitch   bool
	MaxPerMinute int           // per patient; default 6
	RunTimeout   time.Duration // per remedy; default 30s
	Log          *slog.Logger
	Now          func() time.Time
}

// Executor admits and runs steps, one at a time.
type Executor struct {
	cfg Config

	mu      sync.Mutex
	started time.Time // when nonces was created; steps issued before it are refused
	nonces  map[string]time.Time
	recent  map[string][]time.Time
	undo    map[string]undoEntry
	// killing is the local kill switch. It is atomic so turning it on never
	// waits for a running step; Handle reads it at admission and again right
	// before the remedy runs.
	killing atomic.Bool
}

type undoEntry struct {
	patient, remedy string
	undo            remedy.Undo
}

// New returns an executor.
func New(cfg Config) *Executor {
	if cfg.MaxPerMinute <= 0 {
		cfg.MaxPerMinute = 6
	}
	if cfg.RunTimeout <= 0 {
		cfg.RunTimeout = 30 * time.Second
	}
	if cfg.Log == nil {
		cfg.Log = slog.Default()
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	e := &Executor{cfg: cfg, started: cfg.Now(), nonces: map[string]time.Time{}, recent: map[string][]time.Time{}, undo: map[string]undoEntry{}}
	e.killing.Store(cfg.KillSwitch)
	return e
}

// SetKillSwitch turns the local kill switch on or off. It never waits for a
// running step.
func (e *Executor) SetKillSwitch(on bool) { e.killing.Store(on) }

// Handle admits and runs one step for patient, which arrived on the link
// session `session` (a step issued for any other session is a replay). It
// always returns a result.
func (e *Executor) Handle(ctx context.Context, patient, session string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.cfg.Now()
	e.prune(now)

	var target remedy.Target
	step, reason := admission.Admit(env, admission.Context{
		Keys:           e.cfg.Keys,
		Patient:        patient,
		Now:            now,
		StoreStartedAt: e.started,
		SessionID:      session,
		SeenNonce:      func(n []byte) bool { _, seen := e.nonces[hex.EncodeToString(n)]; return seen },
		Registered:     func(name string) bool { _, ok := e.cfg.Remedies[name]; return ok },
		KillSwitch:     e.killing.Load(),
		WithinLimits:   func(*healsv1.TreatmentStep) bool { return len(e.recent[patient]) < e.cfg.MaxPerMinute },
		Validate: func(s *healsv1.TreatmentStep) error {
			var err error
			target, err = e.validate(ctx, patient, s)
			return err
		},
	})
	if reason != "" {
		e.cfg.Log.Warn("treatment refused", "patient", patient, "reason", reason)
		return rejected(env, step, reason)
	}

	e.nonces[hex.EncodeToString(step.GetNonce())] = step.GetExpiresAt().AsTime().Add(admission.Skew)
	e.recent[patient] = append(e.recent[patient], now)
	// Validation may have taken a while: the switch is read again right
	// before the remedy (or rollback) runs.
	if e.killing.Load() {
		e.cfg.Log.Warn("treatment refused", "patient", patient, "reason", admission.KillSwitch)
		return rejected(env, step, admission.KillSwitch)
	}
	result := e.run(ctx, patient, step, target)
	e.cfg.Log.Info("treatment step", "patient", patient, "treatment", step.GetTreatmentId(), "step", step.GetStepIndex(),
		"action", step.GetAction(), "remedy", step.GetRemedy(), "outcome", result.GetOutcome(), "detail", result.GetDetail())
	return result
}

// A rollback must name an undo_ref this executor made, for the same patient
// and remedy; an apply must pass the remedy's validation.
func (e *Executor) validate(ctx context.Context, patient string, s *healsv1.TreatmentStep) (remedy.Target, error) {
	switch s.GetAction() {
	case healsv1.Action_ACTION_APPLY:
		return e.cfg.Remedies[s.GetRemedy()].Validate(ctx, patient, s.GetParams().AsMap())
	case healsv1.Action_ACTION_ROLLBACK:
		u, ok := e.undo[s.GetUndoRef()]
		if !ok || u.patient != patient || u.remedy != s.GetRemedy() {
			return remedy.Target{}, errors.New("unknown undo_ref")
		}
		return remedy.Target{}, nil
	}
	return remedy.Target{}, errors.New("unknown action")
}

func (e *Executor) run(ctx context.Context, patient string, s *healsv1.TreatmentStep, t remedy.Target) *healsv1.TreatmentResult {
	r := e.cfg.Remedies[s.GetRemedy()]
	started := time.Now()
	ctx, cancel := context.WithTimeout(ctx, e.cfg.RunTimeout)
	defer cancel()
	res := &healsv1.TreatmentResult{TreatmentId: s.GetTreatmentId(), StepIndex: s.GetStepIndex()}

	if s.GetAction() == healsv1.Action_ACTION_ROLLBACK {
		ref := s.GetUndoRef()
		err := r.Rollback(ctx, e.undo[ref].undo)
		res.UndoRef = ref
		if err != nil {
			res.Outcome, res.Detail = healsv1.Outcome_OUTCOME_FAILED, short(err)
		} else {
			res.Outcome = healsv1.Outcome_OUTCOME_ROLLED_BACK
			delete(e.undo, ref)
		}
	} else {
		undo, err := r.Apply(ctx, t)
		if err != nil {
			res.Outcome, res.Detail = healsv1.Outcome_OUTCOME_FAILED, short(err)
		} else {
			ref := newRef()
			e.undo[ref] = undoEntry{patient: patient, remedy: s.GetRemedy(), undo: undo}
			res.Outcome, res.UndoRef = healsv1.Outcome_OUTCOME_APPLIED, ref
		}
	}
	res.DurationMs = uint32(time.Since(started).Milliseconds())
	return res
}

// A refused envelope may not decode; answer with what can be read.
func rejected(env *healsv1.SignedEnvelope, step *healsv1.TreatmentStep, reason admission.Reason) *healsv1.TreatmentResult {
	if step == nil {
		step = &healsv1.TreatmentStep{}
		_ = proto.Unmarshal(env.GetPayload(), step)
	}
	return &healsv1.TreatmentResult{
		TreatmentId: step.GetTreatmentId(), StepIndex: step.GetStepIndex(),
		Outcome: healsv1.Outcome_OUTCOME_REJECTED, RejectReason: admission.Wire(reason),
	}
}

func (e *Executor) prune(now time.Time) {
	for n, until := range e.nonces {
		if now.After(until) {
			delete(e.nonces, n)
		}
	}
	for p, times := range e.recent {
		kept := times[:0]
		for _, t := range times {
			if now.Sub(t) < time.Minute {
				kept = append(kept, t)
			}
		}
		e.recent[p] = kept
	}
}

func newRef() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func short(err error) string {
	s := fmt.Sprint(err)
	if len(s) > 200 {
		s = s[:200]
	}
	return s
}
