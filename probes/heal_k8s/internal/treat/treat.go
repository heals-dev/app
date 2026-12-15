// Package treat runs signed treatment steps from the healer in heal-k8s:
// the admission checks (protocol/admission, the same order and vectors as
// the BEAM probe), then the remedy with a deadline. Undo data stays here,
// behind an opaque undo_ref, and is used up when its rollback starts. One
// executor serves every patient's link.
//
// Steps of one patient run one at a time; steps of different patients don't
// wait for each other. Kubernetes API calls (validation, the remedy) run with
// a deadline (RunTimeout) and outside the executor's lock, which guards only
// the bookkeeping: nonces, rate limits and undo data.
//
// A step whose outcome is unknown gets no answer: one that overran its
// deadline, or whose Kubernetes call ended in a way that leaves open whether
// the write took effect (a timeout, a lost connection). A failure would tell
// the healer nothing changed, and it would record the treatment as rolled
// back while the change stayed in place, with its undo data lost. Without an
// answer the healer times the step out and ends the treatment interrupted,
// freezing the patient until a person looks.
//
// A step refused without a signature check (past the bad-signature cutoff)
// can't spend its nonce, so its envelope is remembered for the patient's
// session (MaxRefused) and, sent again, refused as a replay: a step the
// healer was told didn't run never runs later. Refusals are logged at most
// MaxRefusalLogs times a minute for each patient.
//
// Undo data is bounded: at most MaxUndo entries, each kept for at most
// UndoTTL. Past either bound the oldest is forgotten, and a rollback of a
// forgotten undo_ref is refused (invalid_params), like any unknown one.
package treat

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/heals-dev/app/probes/heal_k8s/internal/remedy"
	"github.com/heals-dev/app/protocol/admission"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"github.com/heals-dev/app/protocol/probelink"
	"google.golang.org/protobuf/proto"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
)

// The bounds on undo data, the same in every heals probe and SDK.
const (
	MaxUndo = 1000
	UndoTTL = 24 * time.Hour
	// MaxBadSignatures a minute, per patient: past it the patient's steps
	// are refused (rate_limited) without being verified until the minute
	// has passed, so a flood of forged envelopes costs no signature checks.
	// The same bound as the SDKs.
	MaxBadSignatures = 10
	// MaxRefused is how many envelopes refused unverified (past the
	// bad-signature cutoff) are remembered for a patient's session: such a
	// step can't spend its nonce, so its envelope is remembered instead and,
	// sent again in the session, refused as a replay. Past it every step of
	// that session is refused. The same bound as the BEAM probe.
	MaxRefused = 1000
	// MaxRefusalLogs is how many refusals are logged a minute for each
	// patient; the rest are counted in the next line that is logged.
	MaxRefusalLogs = 10
)

// Config for the executor.
type Config struct {
	Keys         map[string]admission.Key // pinned healer keys; none means nothing runs
	Remedies     map[string]remedy.Remedy
	KillSwitch   bool
	MaxPerMinute int           // per patient; default 6
	RunTimeout   time.Duration // per validation and per remedy; default 30s
	MaxUndo      int           // undo entries kept; default MaxUndo
	UndoTTL      time.Duration // how long an undo entry is kept; default UndoTTL
	Log          *slog.Logger
	Now          func() time.Time
}

// Executor admits and runs steps, one at a time for each patient.
type Executor struct {
	cfg Config

	// mu guards the bookkeeping below. It is never held across a Kubernetes
	// API call: those run under the patient's own turn (turns).
	mu      sync.Mutex
	turns   map[string]*turn
	started time.Time // when nonces was created; steps issued before it are refused
	nonces  map[string]time.Time
	recent  map[string][]time.Time
	badSigs map[string][]time.Time // per patient, the last minute's bad signatures
	refused map[string]*refusedSteps
	logs    map[string]*refusalLog
	undo    map[string]undoEntry
	undoSeq uint64
	// killing is the local kill switch. It is atomic so turning it on never
	// waits for a running step; Handle reads it at admission and again right
	// before the remedy runs.
	killing atomic.Bool
}

// refusedSteps are the digests of the envelopes a patient's session had
// refused without a signature check.
type refusedSteps struct {
	session string
	digests map[[sha256.Size]byte]struct{}
}

// refusalLog limits a patient's refusal log lines to MaxRefusalLogs a minute.
type refusalLog struct {
	times    []time.Time
	unlogged int
}

type undoEntry struct {
	patient, remedy string
	undo            remedy.Undo
	at              time.Time
	seq             uint64 // order of keeping: the lowest is forgotten first
}

// turn lets one step of a patient run at a time. users counts the steps
// holding or waiting for it, so an idle patient's turn is dropped.
type turn struct {
	ch    chan struct{}
	users int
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
	if cfg.MaxUndo <= 0 {
		cfg.MaxUndo = MaxUndo
	}
	if cfg.UndoTTL <= 0 {
		cfg.UndoTTL = UndoTTL
	}
	e := &Executor{cfg: cfg, started: cfg.Now(), turns: map[string]*turn{}, nonces: map[string]time.Time{}, recent: map[string][]time.Time{}, badSigs: map[string][]time.Time{}, refused: map[string]*refusedSteps{}, logs: map[string]*refusalLog{}, undo: map[string]undoEntry{}}
	e.killing.Store(cfg.KillSwitch)
	return e
}

// SetKillSwitch turns the local kill switch on or off. It never waits for a
// running step.
func (e *Executor) SetKillSwitch(on bool) { e.killing.Store(on) }

// Handle admits and runs one step for patient, which arrived on the link
// session `session` (a step issued for any other session is a replay). It
// returns a result, or nil when the step's outcome is unknown (see the
// package doc): nil is not to be answered. Steps for the same patient run one at a time; a
// step whose ctx (its session) ends while it waits for its turn is refused
// (rate_limited) without running, and one whose session ends after admission
// is refused as a replay right before its remedy would run: its result and
// undo_ref could no longer reach the healer.
func (e *Executor) Handle(ctx context.Context, patient, session string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
	release, ok := e.take(ctx, patient)
	if !ok {
		e.logRefusal(patient, admission.RateLimited)
		return rejected(env, nil, admission.RateLimited)
	}
	defer release()

	// Past the bad-signature cutoff a step is refused unverified, so it
	// can't spend its nonce: its envelope is remembered for the session, and
	// sent again it is a replay (MaxRefused).
	e.mu.Lock()
	now := e.cfg.Now()
	e.prune(now)
	digest := sha256.Sum256(env.GetPayload())
	r := e.refused[patient]
	if r == nil || r.session != session {
		r = &refusedSteps{session: session, digests: map[[sha256.Size]byte]struct{}{}}
		e.refused[patient] = r
	}
	_, again := r.digests[digest]
	full := len(r.digests) >= MaxRefused
	flooded := len(e.badSigs[patient]) >= MaxBadSignatures
	if flooded && !again && !full {
		r.digests[digest] = struct{}{}
	}
	e.mu.Unlock()
	switch {
	case again:
		e.logRefusal(patient, admission.Replay)
		return rejected(env, nil, admission.Replay)
	case full || flooded:
		e.logRefusal(patient, admission.RateLimited)
		return rejected(env, nil, admission.RateLimited)
	}

	var target remedy.Target
	var invalid error
	step, reason := admission.Admit(env, admission.Context{
		Keys:           e.cfg.Keys,
		Patient:        patient,
		Now:            now,
		StoreStartedAt: e.started,
		SessionID:      session,
		SeenNonce:      e.seen,
		Registered:     func(name string) bool { _, ok := e.cfg.Remedies[name]; return ok },
		KillSwitch:     e.killing.Load(),
		WithinLimits:   func(*healsv1.TreatmentStep) bool { return e.within(patient) },
		Validate: func(s *healsv1.TreatmentStep) error {
			vctx, cancel := context.WithTimeout(ctx, e.cfg.RunTimeout)
			defer cancel()
			var err error
			target, err = e.validate(vctx, patient, s)
			invalid = err
			return err
		},
	})
	// A step refused past the session check spends its nonce as well: sent
	// again later in the session, it is a replay, not a second chance.
	if step != nil && admission.SpendsNonce(reason) {
		if spent := e.record(patient, step, now, reason == ""); reason == "" {
			reason = spent
		}
	}
	if reason == admission.BadSignature {
		e.mu.Lock()
		e.badSigs[patient] = append(e.badSigs[patient], now)
		if len(e.badSigs[patient]) == MaxBadSignatures {
			e.cfg.Log.Warn("too many bad signatures; refusing this patient's steps unverified for a minute", "patient", patient)
		}
		e.mu.Unlock()
	}
	if reason != "" {
		e.logRefusal(patient, reason)
		res := rejected(env, step, reason)
		// Why the remedy refused (rollback_rollout: no revision known to
		// work, or the current one ran stable): the healer records it.
		if reason == admission.InvalidParams && invalid != nil {
			res.Detail = cutDetail(fmt.Sprint(invalid), maxNoteBytes)
		}
		return res
	}

	// Validation may have taken a while: the switch is read again right
	// before the remedy (or rollback) runs.
	if e.killing.Load() {
		e.logRefusal(patient, admission.KillSwitch)
		return rejected(env, step, admission.KillSwitch)
	}
	// So may the session have ended.
	if ctx.Err() != nil {
		e.logRefusal(patient, admission.Replay)
		return rejected(env, step, admission.Replay)
	}
	result := e.run(ctx, patient, step, target)
	if result == nil {
		e.cfg.Log.Warn("treatment step outcome unknown; not answered, so the healer ends it interrupted", "patient", patient,
			"treatment", probelink.LogString(step.GetTreatmentId()), "step", step.GetStepIndex(),
			"action", step.GetAction(), "remedy", probelink.LogString(step.GetRemedy()))
		return nil
	}
	// Ids and names come from the healer: quoted and bounded in the log.
	e.cfg.Log.Info("treatment step", "patient", patient, "treatment", probelink.LogString(step.GetTreatmentId()), "step", step.GetStepIndex(),
		"action", step.GetAction(), "remedy", probelink.LogString(step.GetRemedy()), "outcome", result.GetOutcome(), "detail", result.GetDetail())
	return result
}

// logRefusal logs a refused step, at most MaxRefusalLogs times a minute for
// each patient: a peer replaying envelopes can't flood the operator's log.
// The rest are counted and reported with the next line that is logged.
func (e *Executor) logRefusal(patient string, reason admission.Reason) {
	e.mu.Lock()
	now := e.cfg.Now()
	l := e.logs[patient]
	if l == nil {
		l = &refusalLog{}
		e.logs[patient] = l
	}
	kept := l.times[:0]
	for _, t := range l.times {
		if now.Sub(t) < time.Minute {
			kept = append(kept, t)
		}
	}
	l.times = kept
	if len(l.times) >= MaxRefusalLogs {
		l.unlogged++
		e.mu.Unlock()
		return
	}
	l.times = append(l.times, now)
	unlogged := l.unlogged
	l.unlogged = 0
	e.mu.Unlock()
	e.cfg.Log.Warn("treatment refused", "patient", patient, "reason", reason, "not_logged", unlogged)
}

// take waits for patient's turn, or for ctx to end (false). The returned
// func gives the turn back.
func (e *Executor) take(ctx context.Context, patient string) (func(), bool) {
	e.mu.Lock()
	t := e.turns[patient]
	if t == nil {
		t = &turn{ch: make(chan struct{}, 1)}
		e.turns[patient] = t
	}
	t.users++
	e.mu.Unlock()

	leave := func() {
		e.mu.Lock()
		if t.users--; t.users == 0 {
			delete(e.turns, patient)
		}
		e.mu.Unlock()
	}
	select {
	case t.ch <- struct{}{}:
		// select picks at random when the turn frees as ctx ends: a session
		// that ended while the step waited never gets the turn.
		if ctx.Err() != nil {
			<-t.ch
			leave()
			return nil, false
		}
		return func() { <-t.ch; leave() }, true
	case <-ctx.Done():
		leave()
		return nil, false
	}
}

func (e *Executor) seen(nonce []byte) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	_, ok := e.nonces[hex.EncodeToString(nonce)]
	return ok
}

func (e *Executor) within(patient string) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return len(e.recent[patient]) < e.cfg.MaxPerMinute
}

// record spends a step's nonce and, when it was admitted, counts it against
// the rate limit. The nonce is checked again: validation ran without the
// lock, so a step that another call spent meanwhile is a replay.
func (e *Executor) record(patient string, step *healsv1.TreatmentStep, now time.Time, admitted bool) admission.Reason {
	e.mu.Lock()
	defer e.mu.Unlock()
	nonce := hex.EncodeToString(step.GetNonce())
	if _, seen := e.nonces[nonce]; seen {
		return admission.Replay
	}
	e.nonces[nonce] = step.GetExpiresAt().AsTime().Add(admission.Skew)
	if admitted {
		e.recent[patient] = append(e.recent[patient], now)
	}
	return ""
}

// A rollback must name an undo_ref this executor made, for the same patient
// and remedy; an apply must pass the remedy's validation.
func (e *Executor) validate(ctx context.Context, patient string, s *healsv1.TreatmentStep) (remedy.Target, error) {
	switch s.GetAction() {
	case healsv1.Action_ACTION_APPLY:
		return e.cfg.Remedies[s.GetRemedy()].Validate(ctx, patient, s.GetParams().AsMap())
	case healsv1.Action_ACTION_ROLLBACK:
		e.mu.Lock()
		u, ok := e.undo[s.GetUndoRef()]
		e.mu.Unlock()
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
	timeout := e.cfg.RunTimeout
	if tm, ok := r.(remedy.Timed); ok && tm.RunTimeout() > timeout {
		timeout = tm.RunTimeout()
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	res := &healsv1.TreatmentResult{TreatmentId: s.GetTreatmentId(), StepIndex: s.GetStepIndex()}

	if s.GetAction() == healsv1.Action_ACTION_ROLLBACK {
		ref := s.GetUndoRef()
		// The undo is used up as its rollback starts, whatever the outcome:
		// a rollback that failed or overran can't run a second time.
		e.mu.Lock()
		u, ok := e.undo[ref]
		delete(e.undo, ref)
		e.mu.Unlock()
		res.UndoRef = ref
		var err error
		if !ok {
			// Forgotten since validation (its age ran out).
			err = errors.New("unknown undo_ref")
		} else {
			err = r.Rollback(ctx, u.undo)
		}
		if err != nil && unknownOutcome(ctx, err) {
			return nil
		}
		if err != nil {
			res.Outcome, res.Detail = healsv1.Outcome_OUTCOME_FAILED, short(err)
		} else {
			res.Outcome = healsv1.Outcome_OUTCOME_ROLLED_BACK
		}
	} else {
		undo, err := r.Apply(ctx, t)
		if err != nil && unknownOutcome(ctx, err) {
			return nil
		}
		if err != nil {
			res.Outcome, res.Detail = healsv1.Outcome_OUTCOME_FAILED, short(err)
		} else {
			// What a read-only remedy captured goes with the result; only
			// an empty undo is kept, so the undo store never holds evidence.
			if c, ok := undo.(remedy.Captured); ok {
				res.Evidence, undo = c.Evidence, remedy.Captured{}
			}
			ref := newRef()
			e.keep(ref, undoEntry{patient: patient, remedy: s.GetRemedy(), undo: undo})
			res.Outcome, res.UndoRef = healsv1.Outcome_OUTCOME_APPLIED, ref
			if n, ok := r.(remedy.Noted); ok {
				res.Detail = n.AppliedNote()
			}
			if x, ok := undo.(remedy.Explained); ok {
				res.Detail = cutDetail(x.Note(), maxNoteBytes)
			}
		}
	}
	res.DurationMs = uint32(time.Since(started).Milliseconds())
	return res
}

// unknownOutcome says whether a remedy's error leaves open whether its
// change took effect: the step's deadline or session ended, or the
// Kubernetes API's answer was a timeout or never came.
func unknownOutcome(ctx context.Context, err error) bool {
	var netErr net.Error
	return ctx.Err() != nil ||
		errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) ||
		apierrors.IsTimeout(err) || apierrors.IsServerTimeout(err) ||
		errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, syscall.ECONNRESET) ||
		errors.As(err, &netErr)
}

// keep stores an undo entry, forgetting the oldest ones past MaxUndo.
func (e *Executor) keep(ref string, u undoEntry) {
	e.mu.Lock()
	defer e.mu.Unlock()
	for len(e.undo) >= e.cfg.MaxUndo {
		oldest, first := "", true
		for r, x := range e.undo {
			if first || x.seq < e.undo[oldest].seq {
				oldest, first = r, false
			}
		}
		delete(e.undo, oldest)
	}
	e.undoSeq++
	u.at, u.seq = e.cfg.Now(), e.undoSeq
	e.undo[ref] = u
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

// NonceMargin is how long a nonce is kept after the last instant its step
// is still fresh. A step's freshness is judged against a now read earlier
// than its nonce check, and another patient's step can prune meanwhile with
// a later now; the margin also covers a small backward step of the clock.
const NonceMargin = time.Minute

func (e *Executor) prune(now time.Time) {
	for n, until := range e.nonces {
		if now.After(until.Add(NonceMargin)) {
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
		if len(kept) == 0 {
			delete(e.recent, p)
		} else {
			e.recent[p] = kept
		}
	}
	for p, times := range e.badSigs {
		kept := times[:0]
		for _, t := range times {
			if now.Sub(t) < time.Minute {
				kept = append(kept, t)
			}
		}
		if len(kept) == 0 {
			delete(e.badSigs, p)
		} else {
			e.badSigs[p] = kept
		}
	}
	for ref, u := range e.undo {
		if now.Sub(u.at) >= e.cfg.UndoTTL {
			delete(e.undo, ref)
		}
	}
}

func newRef() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// maxNoteBytes bounds an Explained remedy's note: the healer keeps at most
// 1,024 bytes of a detail.
const maxNoteBytes = 1000

// cutDetail is s as valid UTF-8, at most n bytes, cut on a character
// boundary.
func cutDetail(s string, n int) string {
	s = strings.ToValidUTF8(s, "\uFFFD")
	if len(s) > n {
		for n > 0 && !utf8.RuneStart(s[n]) {
			n--
		}
		s = s[:n]
	}
	return s
}

// short is an error as a result detail: valid UTF-8 (proto3 refuses to
// send anything else, and a result that can't be sent ends the session and
// leaves the treatment interrupted) and at most 200 bytes, cut on a
// character boundary.
func short(err error) string { return cutDetail(fmt.Sprint(err), 200) }
