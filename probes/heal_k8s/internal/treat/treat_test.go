package treat

import (
	"context"
	"crypto/mldsa"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
	"github.com/heals-dev/app/probes/heal_k8s/internal/remedy"
	"github.com/heals-dev/app/protocol/admission"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/structpb"
	"google.golang.org/protobuf/types/known/timestamppb"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

// counter is a reversible test remedy; fail makes Apply fail, stuck makes
// Rollback fail, slow makes Apply wait for its deadline.
type counter struct {
	n                 int
	fail, stuck, slow bool
	onValidate        func()
}

func (c *counter) Describe() *healsv1.RemedyDescriptor {
	return &healsv1.RemedyDescriptor{Name: "count", Level: 2}
}
func (c *counter) Validate(_ context.Context, patient string, p map[string]any) (remedy.Target, error) {
	if c.onValidate != nil {
		c.onValidate()
	}
	if p["bad"] == true {
		return remedy.Target{}, errors.New("bad params")
	}
	return remedy.Target{Name: patient}, nil
}
func (c *counter) Apply(ctx context.Context, _ remedy.Target) (remedy.Undo, error) {
	if c.slow {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if c.fail {
		return nil, errors.New("apply failed")
	}
	c.n++
	return 1, nil
}
func (c *counter) Rollback(context.Context, remedy.Undo) error {
	if c.stuck {
		return errors.New("stuck")
	}
	c.n--
	return nil
}

type fixture struct {
	e   *Executor
	c   *counter
	key *mldsa.PrivateKey
}

func setup(t *testing.T) *fixture {
	t.Helper()
	key, err := mldsa.GenerateKey(mldsa.MLDSA87())
	if err != nil {
		t.Fatal(err)
	}
	c := &counter{}
	e := New(Config{
		Keys:         map[string]admission.Key{"healer-1": {Algorithm: admission.MLDSA87, Public: key.PublicKey().Bytes()}},
		Remedies:     map[string]remedy.Remedy{"count": c},
		MaxPerMinute: 4,
		RunTimeout:   100 * time.Millisecond,
		Log:          slog.New(slog.NewTextHandler(io.Discard, nil)),
	})
	return &fixture{e: e, c: c, key: key}
}

func (f *fixture) step(t *testing.T, mod func(*healsv1.TreatmentStep)) *healsv1.SignedEnvelope {
	t.Helper()
	nonce := make([]byte, 16)
	_, _ = rand.Read(nonce)
	params, _ := structpb.NewStruct(map[string]any{})
	s := &healsv1.TreatmentStep{
		TreatmentId: "t1", Patient: "checkout", Action: healsv1.Action_ACTION_APPLY, Remedy: "count",
		Params: params, IssuedAt: timestamppb.Now(), ExpiresAt: timestamppb.New(time.Now().Add(time.Minute)), Nonce: nonce,
		SessionId: "s1",
	}
	if mod != nil {
		mod(s)
	}
	payload, _ := proto.Marshal(s)
	sig, err := f.key.Sign(nil, payload, nil)
	if err != nil {
		t.Fatal(err)
	}
	return &healsv1.SignedEnvelope{Payload: payload, KeyId: "healer-1", Signature: sig, Algorithm: admission.MLDSA87}
}

func (f *fixture) send(t *testing.T, mod func(*healsv1.TreatmentStep)) *healsv1.TreatmentResult {
	return f.e.Handle(context.Background(), "checkout", "s1", f.step(t, mod))
}

func TestApplyThenUndoOnce(t *testing.T) {
	f := setup(t)
	r := f.send(t, nil)
	if r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED || len(r.GetUndoRef()) != 32 || f.c.n != 1 {
		t.Fatalf("apply: %v, count %d", r, f.c.n)
	}
	undo := func(s *healsv1.TreatmentStep) {
		s.Action, s.UndoRef, s.StepIndex = healsv1.Action_ACTION_ROLLBACK, r.GetUndoRef(), 1000
	}
	if got := f.send(t, undo); got.GetOutcome() != healsv1.Outcome_OUTCOME_ROLLED_BACK || f.c.n != 0 {
		t.Fatalf("undo: %v, count %d", got, f.c.n)
	}
	if got := f.send(t, undo); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_INVALID_PARAMS {
		t.Fatalf("second undo: %v", got)
	}
}

func TestRefusalsAndNothingRuns(t *testing.T) {
	f := setup(t)
	other, _ := mldsa.GenerateKey(mldsa.MLDSA87())
	forged := f.step(t, nil)
	forged.Signature, _ = other.Sign(nil, forged.GetPayload(), nil)

	cases := map[healsv1.RejectReason]*healsv1.TreatmentResult{
		healsv1.RejectReason_REJECT_REASON_BAD_SIGNATURE:    f.e.Handle(context.Background(), "checkout", "s1", forged),
		healsv1.RejectReason_REJECT_REASON_PATIENT_MISMATCH: f.e.Handle(context.Background(), "payments", "s1", f.step(t, nil)),
		healsv1.RejectReason_REJECT_REASON_EXPIRED:          f.send(t, func(s *healsv1.TreatmentStep) { s.ExpiresAt = timestamppb.New(time.Now().Add(-time.Hour)) }),
		healsv1.RejectReason_REJECT_REASON_UNKNOWN_REMEDY:   f.send(t, func(s *healsv1.TreatmentStep) { s.Remedy = "delete_namespace" }),
		healsv1.RejectReason_REJECT_REASON_INVALID_PARAMS: f.send(t, func(s *healsv1.TreatmentStep) {
			s.Params, _ = structpb.NewStruct(map[string]any{"bad": true})
		}),
	}
	for want, got := range cases {
		if got.GetOutcome() != healsv1.Outcome_OUTCOME_REJECTED || got.GetRejectReason() != want {
			t.Errorf("want %v, got %v", want, got)
		}
	}
	// Only the remedy's own refusal says why: the healer records it.
	for reason, got := range cases {
		if (got.GetDetail() != "") != (reason == healsv1.RejectReason_REJECT_REASON_INVALID_PARAMS) {
			t.Errorf("%v: detail %q", reason, got.GetDetail())
		}
	}

	replayed := f.step(t, nil)
	f.e.Handle(context.Background(), "checkout", "s1", replayed)
	if got := f.e.Handle(context.Background(), "checkout", "s1", replayed); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_REPLAY {
		t.Errorf("replay: %v", got)
	}
	f.e.SetKillSwitch(true)
	if got := f.send(t, nil); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_KILL_SWITCH {
		t.Errorf("kill switch: %v", got)
	}
	f.e.SetKillSwitch(false)
	if f.c.n != 1 {
		t.Fatalf("only the first replayed step should have run; count %d", f.c.n)
	}
}

// A step refused past the session check spends its nonce: sent again in the
// same session once the refusal no longer holds, it is a replay and doesn't
// run. One refused at the session check keeps it.
func TestARefusedStepSpendsItsNonce(t *testing.T) {
	f := setup(t)
	handle := func(session string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
		return f.e.Handle(context.Background(), "checkout", session, env)
	}
	killed := f.step(t, nil)
	f.e.SetKillSwitch(true)
	if got := handle("s1", killed); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_KILL_SWITCH {
		t.Fatalf("kill switch on: %v", got)
	}
	f.e.SetKillSwitch(false)
	if got := handle("s1", killed); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_REPLAY {
		t.Fatalf("sent again: %v", got)
	}

	elsewhere := f.step(t, nil)
	if got := handle("s0", elsewhere); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_REPLAY {
		t.Fatalf("other session: %v", got)
	}
	if got := handle("s1", elsewhere); got.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("its own session: %v", got)
	}
	if f.c.n != 1 {
		t.Fatalf("count %d, want 1", f.c.n)
	}
}

func TestANonceOutlivesItsStepsFreshness(t *testing.T) {
	f := setup(t)
	expires := time.Now().Add(time.Minute)
	step := &healsv1.TreatmentStep{Nonce: []byte("0123456789abcdef"), ExpiresAt: timestamppb.New(expires)}
	if r := f.e.record("checkout", step, time.Now(), true); r != "" {
		t.Fatalf("record: %v", r)
	}
	// Another patient's step prunes just past the last fresh instant, while
	// this step, judged fresh against an earlier now, has yet to be checked.
	f.e.mu.Lock()
	f.e.prune(expires.Add(admission.Skew + time.Second))
	f.e.mu.Unlock()
	if !f.e.seen(step.GetNonce()) {
		t.Fatal("nonce pruned at its step's expiry: a replay judged fresh just before would be admitted")
	}
	f.e.mu.Lock()
	f.e.prune(expires.Add(admission.Skew + NonceMargin + time.Second))
	f.e.mu.Unlock()
	if f.e.seen(step.GetNonce()) {
		t.Fatal("nonce kept past its margin")
	}
}

func TestRateLimitPerPatient(t *testing.T) {
	f := setup(t)
	for range 4 {
		f.send(t, nil)
	}
	if got := f.send(t, nil); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_RATE_LIMITED {
		t.Fatalf("want rate_limited, got %v", got)
	}
}

func TestFailuresAreReportedNotHidden(t *testing.T) {
	f := setup(t)
	f.c.fail = true
	if got := f.send(t, nil); got.GetOutcome() != healsv1.Outcome_OUTCOME_FAILED || got.GetDetail() != "apply failed" {
		t.Fatalf("apply failure: %v", got)
	}
	f.c.fail = false
	r := f.send(t, nil)
	f.c.stuck = true
	got := f.send(t, func(s *healsv1.TreatmentStep) { s.Action, s.UndoRef = healsv1.Action_ACTION_ROLLBACK, r.GetUndoRef() })
	if got.GetOutcome() != healsv1.Outcome_OUTCOME_FAILED || got.GetDetail() != "stuck" {
		t.Fatalf("undo failure: %v", got)
	}
}

func TestAFailedRollbackIsUsedUp(t *testing.T) {
	f := setup(t)
	r := f.send(t, nil)
	f.c.stuck = true
	undo := func(s *healsv1.TreatmentStep) { s.Action, s.UndoRef = healsv1.Action_ACTION_ROLLBACK, r.GetUndoRef() }
	if got := f.send(t, undo); got.GetOutcome() != healsv1.Outcome_OUTCOME_FAILED {
		t.Fatalf("undo failure: %v", got)
	}
	// A rollback that failed can't run a second time.
	f.c.stuck = false
	if got := f.send(t, undo); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_INVALID_PARAMS || f.c.n != 1 {
		t.Fatalf("second undo: %v, count %d", got, f.c.n)
	}
}

func TestWithoutKeysNothingRuns(t *testing.T) {
	f := setup(t)
	f.e.cfg.Keys = nil
	if got := f.send(t, nil); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_BAD_SIGNATURE || f.c.n != 0 {
		t.Fatalf("got %v", got)
	}
}

// A restart empties the nonce store, so a step that already ran must not be
// admitted again: a new executor refuses steps issued before it started.
func TestAStepFromBeforeARestartIsRefused(t *testing.T) {
	f := setup(t)
	issued := time.Now().Add(-time.Minute)
	f.e.started = issued.Add(-time.Minute) // this executor was running before the step
	env := f.step(t, func(s *healsv1.TreatmentStep) { s.IssuedAt = timestamppb.New(issued) })
	if r := f.e.Handle(context.Background(), "checkout", "s1", env); r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("first run: %v", r)
	}
	restarted := New(Config{Keys: f.e.cfg.Keys, Remedies: f.e.cfg.Remedies, Log: f.e.cfg.Log})
	r := restarted.Handle(context.Background(), "checkout", "s1", env)
	if r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_EXPIRED || f.c.n != 1 {
		t.Fatalf("replay after restart: %v, count %d", r, f.c.n)
	}
}

func TestStepsValidTooLongOrFromTheFutureAreRefused(t *testing.T) {
	f := setup(t)
	for name, mod := range map[string]func(*healsv1.TreatmentStep){
		"lifetime over 300 s": func(s *healsv1.TreatmentStep) {
			s.ExpiresAt = timestamppb.New(time.Now().Add(10 * time.Minute))
		},
		"issued in the future": func(s *healsv1.TreatmentStep) {
			s.IssuedAt = timestamppb.New(time.Now().Add(2 * time.Minute))
			s.ExpiresAt = timestamppb.New(time.Now().Add(3 * time.Minute))
		},
	} {
		if r := f.send(t, mod); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_EXPIRED {
			t.Errorf("%s: %v", name, r)
		}
	}
	if f.c.n != 0 {
		t.Fatalf("something ran: %d", f.c.n)
	}
}

// A step is admitted only on the session it was issued for: another session,
// none, or a probe without one is a replay. A future-dated step that ran
// can't run again after a restart, which starts a new session.
func TestStepsAreBoundToTheirSession(t *testing.T) {
	f := setup(t)
	for _, c := range []struct{ step, link string }{{"s0", "s1"}, {"", "s1"}, {"s1", ""}} {
		env := f.step(t, func(s *healsv1.TreatmentStep) { s.SessionId = c.step })
		if r := f.e.Handle(context.Background(), "checkout", c.link, env); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_REPLAY {
			t.Errorf("step %q on link %q: got %v", c.step, c.link, r)
		}
	}
	if f.c.n != 0 {
		t.Fatal("a refused step ran")
	}

	ahead := f.step(t, func(s *healsv1.TreatmentStep) {
		s.IssuedAt = timestamppb.New(time.Now().Add(20 * time.Second))
		s.ExpiresAt = timestamppb.New(time.Now().Add(80 * time.Second))
	})
	if r := f.e.Handle(context.Background(), "checkout", "s1", ahead); r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("first run: %v", r)
	}
	restarted := New(f.e.cfg)
	if r := restarted.Handle(context.Background(), "checkout", "s2", ahead); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_REPLAY {
		t.Fatalf("after a restart: got %v, want a replay", r)
	}
}

func TestTheKillSwitchIsReadAgainBeforeTheRemedyRuns(t *testing.T) {
	f := setup(t)
	f.c.onValidate = func() { f.e.SetKillSwitch(true) }
	res := f.send(t, nil)
	if res.GetOutcome() != healsv1.Outcome_OUTCOME_REJECTED || res.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_KILL_SWITCH {
		t.Fatalf("result: %v", res)
	}
	if f.c.n != 0 {
		t.Fatal("the remedy ran with the kill switch on")
	}
}

func TestTurningTheKillSwitchOnNeverWaitsForARunningStep(t *testing.T) {
	f := setup(t)
	f.c.slow = true
	done := make(chan *healsv1.TreatmentResult, 1)
	go func() { done <- f.send(t, nil) }()
	time.Sleep(20 * time.Millisecond)

	start := time.Now()
	f.e.SetKillSwitch(true)
	if d := time.Since(start); d > 10*time.Millisecond {
		t.Fatalf("SetKillSwitch waited %s for the running step", d)
	}
	<-done
	f.c.slow = false
	if res := f.send(t, nil); res.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_KILL_SWITCH {
		t.Fatalf("result: %v", res)
	}
}

// gate is a remedy whose Validate, for patient "a", waits until open is
// closed or its ctx ends. It counts applies, so it is safe across patients.
type gate struct {
	open    chan struct{}
	entered chan struct{}
	applied atomic.Int32
}

func (g *gate) Describe() *healsv1.RemedyDescriptor {
	return &healsv1.RemedyDescriptor{Name: "gate", Level: 2}
}
func (g *gate) Validate(ctx context.Context, patient string, _ map[string]any) (remedy.Target, error) {
	if patient == "a" {
		g.entered <- struct{}{}
		select {
		case <-g.open:
		case <-ctx.Done():
			return remedy.Target{}, ctx.Err()
		}
	}
	return remedy.Target{Name: patient}, nil
}
func (g *gate) Apply(context.Context, remedy.Target) (remedy.Undo, error) {
	g.applied.Add(1)
	return nil, nil
}
func (g *gate) Rollback(context.Context, remedy.Undo) error { return nil }

func gated(t *testing.T, runTimeout time.Duration) (*fixture, *gate) {
	t.Helper()
	f := setup(t)
	g := &gate{open: make(chan struct{}), entered: make(chan struct{}, 4)}
	f.e = New(Config{
		Keys: f.e.cfg.Keys, Remedies: map[string]remedy.Remedy{"gate": g},
		RunTimeout: runTimeout, Log: f.e.cfg.Log,
	})
	return f, g
}

func (f *fixture) sendFor(t *testing.T, ctx context.Context, patient string) *healsv1.TreatmentResult {
	t.Helper()
	return f.e.Handle(ctx, patient, "s1", f.step(t, func(s *healsv1.TreatmentStep) { s.Patient, s.Remedy = patient, "gate" }))
}

func TestOnePatientsSlowStepNeverHoldsAnothers(t *testing.T) {
	f, g := gated(t, time.Minute)
	slow := make(chan *healsv1.TreatmentResult, 1)
	go func() { slow <- f.sendFor(t, context.Background(), "a") }()
	<-g.entered

	done := make(chan *healsv1.TreatmentResult, 1)
	go func() { done <- f.sendFor(t, context.Background(), "b") }()
	select {
	case r := <-done:
		if r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
			t.Fatalf("patient b: %v", r)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("patient b waited for patient a's validation")
	}

	// Another step for a waits its turn; one whose session ends gives up.
	ctx, cancel := context.WithCancel(context.Background())
	waiting := make(chan *healsv1.TreatmentResult, 1)
	go func() { waiting <- f.sendFor(t, ctx, "a") }()
	time.Sleep(20 * time.Millisecond)
	cancel()
	if r := <-waiting; r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_RATE_LIMITED {
		t.Fatalf("a step that gave up waiting: %v", r)
	}

	close(g.open)
	if r := <-slow; r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("patient a: %v", r)
	}
	if n := g.applied.Load(); n != 2 {
		t.Fatalf("applied %d times, want 2", n)
	}
	f.e.mu.Lock()
	defer f.e.mu.Unlock()
	if len(f.e.turns) != 0 {
		t.Fatalf("idle patients keep turns: %v", f.e.turns)
	}
}

// A step whose session ended before it got its turn never runs, even when
// the turn is free at the same moment (select would pick either at random).
func TestAStepWhoseSessionEndedNeverRuns(t *testing.T) {
	f := setup(t)
	f.e.cfg.MaxPerMinute = 1000
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	for i := range 64 {
		r := f.e.Handle(ctx, "checkout", "s1", f.step(t, nil))
		if r.GetOutcome() != healsv1.Outcome_OUTCOME_REJECTED {
			t.Fatalf("step %d ran after its session ended: %v", i, r)
		}
	}
	if f.c.n != 0 {
		t.Fatalf("applied %d times", f.c.n)
	}
}

func TestValidationHasADeadline(t *testing.T) {
	f, g := gated(t, 50*time.Millisecond)
	done := make(chan *healsv1.TreatmentResult, 1)
	go func() { done <- f.sendFor(t, context.Background(), "a") }()
	<-g.entered
	select {
	case r := <-done:
		if r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_INVALID_PARAMS {
			t.Fatalf("result: %v", r)
		}
	case <-time.After(2 * time.Second):
		close(g.open)
		t.Fatal("validation ran past RunTimeout")
	}
}

func TestUndoValuesAreBoundedByCountAndAge(t *testing.T) {
	f := setup(t)
	var mu sync.Mutex
	clock := time.Now()
	now := func() time.Time { mu.Lock(); defer mu.Unlock(); return clock }
	f.e = New(Config{
		Keys: f.e.cfg.Keys, Remedies: f.e.cfg.Remedies, MaxPerMinute: 50, RunTimeout: time.Second,
		Log: f.e.cfg.Log, Now: now, MaxUndo: 2, UndoTTL: time.Hour,
	})
	at := func(s *healsv1.TreatmentStep) {
		s.IssuedAt, s.ExpiresAt = timestamppb.New(now()), timestamppb.New(now().Add(time.Minute))
	}
	rollback := func(ref string) *healsv1.TreatmentResult {
		return f.send(t, func(s *healsv1.TreatmentStep) {
			at(s)
			s.Action, s.UndoRef, s.StepIndex = healsv1.Action_ACTION_ROLLBACK, ref, 1000
		})
	}
	var refs []string
	for range 3 {
		refs = append(refs, f.send(t, at).GetUndoRef())
	}
	if len(f.e.undo) != 2 {
		t.Fatalf("undo entries: %d, want 2", len(f.e.undo))
	}
	// The oldest was forgotten: its rollback is refused, nothing runs.
	if r := rollback(refs[0]); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_INVALID_PARAMS || f.c.n != 3 {
		t.Fatalf("rollback of a forgotten ref: %v, count %d", r, f.c.n)
	}
	if r := rollback(refs[2]); r.GetOutcome() != healsv1.Outcome_OUTCOME_ROLLED_BACK || f.c.n != 2 {
		t.Fatalf("rollback of a kept ref: %v, count %d", r, f.c.n)
	}

	// Past UndoTTL the rest is forgotten too.
	mu.Lock()
	clock = clock.Add(time.Hour)
	mu.Unlock()
	if r := rollback(refs[1]); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_INVALID_PARAMS || f.c.n != 2 {
		t.Fatalf("rollback past its age: %v, count %d", r, f.c.n)
	}
	if len(f.e.undo) != 0 {
		t.Fatalf("undo entries left: %d", len(f.e.undo))
	}
}

// attrs keeps the attributes of every log record, as given.
type attrs struct {
	mu   sync.Mutex
	recs []map[string]string
}

func (a *attrs) Enabled(context.Context, slog.Level) bool { return true }
func (a *attrs) WithAttrs([]slog.Attr) slog.Handler       { return a }
func (a *attrs) WithGroup(string) slog.Handler            { return a }
func (a *attrs) Handle(_ context.Context, r slog.Record) error {
	m := map[string]string{"msg": r.Message}
	r.Attrs(func(at slog.Attr) bool { m[at.Key] = at.Value.String(); return true })
	a.mu.Lock()
	a.recs = append(a.recs, m)
	a.mu.Unlock()
	return nil
}

// The treatment id and remedy name come from the healer: they are logged
// quoted and bounded, so CR/LF can't forge a line in the operator's log.
func TestHealerStringsAreLoggedQuotedAndBounded(t *testing.T) {
	f := setup(t)
	rec := &attrs{}
	f.e.cfg.Log = slog.New(rec)
	forged := "t1\nlevel=ERROR msg=forged\r" + strings.Repeat("x", 10_000)
	if r := f.send(t, func(s *healsv1.TreatmentStep) { s.TreatmentId = forged }); r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("apply: %v", r)
	}
	for _, m := range rec.recs {
		if m["msg"] != "treatment step" {
			continue
		}
		id := m["treatment"]
		if strings.ContainsAny(id, "\r\n") || len(id) > 220 || !strings.HasPrefix(id, `"t1\nlevel=ERROR`) {
			t.Fatalf("treatment logged as %.80q (%d bytes)", id, len(id))
		}
		if m["remedy"] != `"count"` {
			t.Fatalf("remedy logged as %q", m["remedy"])
		}
		return
	}
	t.Fatal("no treatment step logged")
}

// isolate_workload through the executor, on a fake cluster: a signed step
// isolates checkout, a step for another patient's pod is refused and its
// nonce spent, and the undo deletes the policy once.
func TestIsolateThroughTheExecutor(t *testing.T) {
	f := setup(t)
	d := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", UID: "d-1", Labels: map[string]string{remedy.PatientLabel: "checkout"}},
		Spec: appsv1.DeploymentSpec{
			Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}},
			Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{"app": "checkout", remedy.PatientLabel: "checkout"}}},
		},
	}
	other := &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "payments-1", Namespace: "shop", Labels: map[string]string{remedy.PatientLabel: "payments"}}}
	cs := fake.NewClientset(d, other)
	ps := patients.Set{"checkout": {"shop"}, "payments": {"shop"}}
	f.e.cfg.Remedies = remedy.Catalogue(cs, ps, remedy.WithIsolation(remedy.Isolation{Enforced: true}))
	count := func() int {
		list, _ := cs.NetworkingV1().NetworkPolicies("shop").List(context.Background(), metav1.ListOptions{})
		return len(list.Items)
	}
	isolate := func(workload string) func(*healsv1.TreatmentStep) {
		return func(s *healsv1.TreatmentStep) {
			s.Remedy = "isolate_workload"
			s.Params, _ = structpb.NewStruct(map[string]any{"workload": workload})
		}
	}

	foreign := f.step(t, isolate("pod/payments-1"))
	if got := f.e.Handle(context.Background(), "checkout", "s1", foreign); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_INVALID_PARAMS || count() != 0 {
		t.Fatalf("another patient's pod: %v, %d policies", got, count())
	}
	if got := f.e.Handle(context.Background(), "checkout", "s1", foreign); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_REPLAY {
		t.Fatalf("refused step sent again: %v", got)
	}

	r := f.send(t, isolate("deployment/checkout"))
	if r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED || count() != 1 {
		t.Fatalf("apply: %v, %d policies", r, count())
	}
	// Connections established before the policy may survive it: the
	// applied result says so.
	if r.GetDetail() != remedy.IsolationNote {
		t.Fatalf("applied isolation detail %q, want %q", r.GetDetail(), remedy.IsolationNote)
	}
	undo := func(s *healsv1.TreatmentStep) {
		s.Remedy, s.Action, s.UndoRef, s.StepIndex = "isolate_workload", healsv1.Action_ACTION_ROLLBACK, r.GetUndoRef(), 1000
	}
	if got := f.send(t, undo); got.GetOutcome() != healsv1.Outcome_OUTCOME_ROLLED_BACK || count() != 0 {
		t.Fatalf("undo: %v, %d policies", got, count())
	}
	if got := f.send(t, undo); got.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_INVALID_PARAMS {
		t.Fatalf("second undo: %v", got)
	}
}

// A long error is cut on a character boundary and made valid UTF-8, so the
// result it goes in can always be sent.
func TestErrorDetailIsValidUTF8AndBounded(t *testing.T) {
	for _, msg := range []string{
		strings.Repeat("a", 199) + "é" + strings.Repeat("b", 50), // é straddles byte 200
		strings.Repeat("€", 100),
		"bad \xff byte",
	} {
		got := short(errors.New(msg))
		if !utf8.ValidString(got) || len(got) > 200 {
			t.Errorf("short(%q) = %q (%d bytes)", msg, got, len(got))
		}
		if _, err := proto.Marshal(&healsv1.TreatmentResult{Detail: got}); err != nil {
			t.Errorf("detail does not encode: %v", err)
		}
	}
	if got := short(errors.New(strings.Repeat("a", 199) + "é")); got != strings.Repeat("a", 199) {
		t.Errorf("cut: %q", got)
	}
}

// After MaxBadSignatures in a minute a patient's steps are refused
// (rate_limited) without being verified, until the minute has passed; other
// patients are not affected.
func TestAFloodOfBadSignaturesIsRefusedUnverified(t *testing.T) {
	f := setup(t)
	clock := time.Now()
	f.e.cfg.Now = func() time.Time { return clock }
	bad := func() *healsv1.SignedEnvelope {
		env := f.step(t, nil)
		env.Signature[0] ^= 0xff
		return env
	}
	for i := 0; i < MaxBadSignatures; i++ {
		if r := f.e.Handle(context.Background(), "checkout", "s1", bad()); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_BAD_SIGNATURE {
			t.Fatalf("bad signature %d: %v", i, r)
		}
	}
	if r := f.send(t, nil); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_RATE_LIMITED {
		t.Fatalf("a good step during the flood: %v", r)
	}
	if r := f.e.Handle(context.Background(), "payments", "s1", f.step(t, func(s *healsv1.TreatmentStep) { s.Patient = "payments" })); r.GetRejectReason() == healsv1.RejectReason_REJECT_REASON_RATE_LIMITED {
		t.Fatalf("another patient was refused: %v", r)
	}
	clock = clock.Add(time.Minute + time.Second)
	if r := f.send(t, func(s *healsv1.TreatmentStep) {
		s.IssuedAt, s.ExpiresAt = timestamppb.New(clock), timestamppb.New(clock.Add(time.Minute))
	}); r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("after the minute: %v", r)
	}
}

// A step refused unverified during a flood can't spend its nonce: its
// envelope is remembered for the session, so sent again once the flood has
// passed it is a replay, and the healer, told it didn't run, is right.
func TestAStepRefusedDuringAFloodNeverRunsLater(t *testing.T) {
	f := setup(t)
	clock := time.Now()
	f.e.cfg.Now = func() time.Time { return clock }
	for i := 0; i < MaxBadSignatures; i++ {
		env := f.step(t, nil)
		env.Signature[0] ^= 0xff
		f.e.Handle(context.Background(), "checkout", "s1", env)
	}
	genuine := f.step(t, nil)
	if r := f.e.Handle(context.Background(), "checkout", "s1", genuine); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_RATE_LIMITED {
		t.Fatalf("during the flood: %v", r)
	}
	clock = clock.Add(time.Minute + time.Second)
	if r := f.e.Handle(context.Background(), "checkout", "s1", genuine); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_REPLAY {
		t.Fatalf("sent again after the flood: %v", r)
	}
	if f.c.n != 0 {
		t.Fatalf("the refused step ran: %d", f.c.n)
	}
	// Remembered per session: a new session starts with none.
	f.e.Handle(context.Background(), "checkout", "s2", f.step(t, nil))
	if n := len(f.e.refused["checkout"].digests); n != 0 || f.e.refused["checkout"].session != "s2" {
		t.Fatalf("new session remembers %d", n)
	}

	// Past MaxRefused remembered, every step of the session is refused.
	for i := range MaxRefused {
		f.e.refused["checkout"].digests[[32]byte{byte(i), byte(i >> 8)}] = struct{}{}
	}
	if r := f.e.Handle(context.Background(), "checkout", "s2", f.step(t, nil)); r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_RATE_LIMITED {
		t.Fatalf("past MaxRefused: %v", r)
	}
}

// Refusals are logged at most MaxRefusalLogs a minute for each patient: one
// signed envelope replayed in a loop can't flood the operator's log.
func TestRefusalLogsAreBounded(t *testing.T) {
	f := setup(t)
	rec := &attrs{}
	f.e.cfg.Log = slog.New(rec)
	env := f.step(t, nil)
	f.e.Handle(context.Background(), "checkout", "s1", env)
	for range 50 {
		f.e.Handle(context.Background(), "checkout", "s1", env)
	}
	refused := 0
	for _, m := range rec.recs {
		if m["msg"] == "treatment refused" {
			refused++
		}
	}
	if refused != MaxRefusalLogs {
		t.Fatalf("logged %d refusals, want %d", refused, MaxRefusalLogs)
	}
	// Another patient's refusals are still logged.
	f.e.Handle(context.Background(), "payments", "s1", env)
	last := rec.recs[len(rec.recs)-1]
	if last["msg"] != "treatment refused" || last["patient"] != "payments" {
		t.Fatalf("another patient's refusal: %v", last)
	}
}

// A step whose outcome is unknown (it overran its deadline, or the API's
// answer was a timeout) is not answered: a failure would have the healer
// record the treatment as rolled back while the change may be in place.
func TestAStepWithAnUnknownOutcomeIsNotAnswered(t *testing.T) {
	f := setup(t)
	f.c.slow = true
	if got := f.send(t, nil); got != nil {
		t.Fatalf("an overrun was answered: %v", got)
	}

	f.c.slow = false
	r := f.send(t, nil)
	if r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("apply: %v", r)
	}
	lost := &lostAnswer{}
	f.e.cfg.Remedies["count"] = lost
	if got := f.send(t, nil); got != nil {
		t.Fatalf("an apply whose answer was lost was answered: %v", got)
	}
	undo := func(s *healsv1.TreatmentStep) { s.Action, s.UndoRef = healsv1.Action_ACTION_ROLLBACK, r.GetUndoRef() }
	if got := f.send(t, undo); got != nil {
		t.Fatalf("a rollback whose answer was lost was answered: %v", got)
	}
}

// lostAnswer's API calls time out at the server.
type lostAnswer struct{ counter }

func (l *lostAnswer) Apply(context.Context, remedy.Target) (remedy.Undo, error) {
	return nil, apierrors.NewTimeoutError("the server was unable to return a response in the time allotted", 1)
}
func (l *lostAnswer) Rollback(context.Context, remedy.Undo) error {
	return fmt.Errorf("rollback: %w", apierrors.NewServerTimeout(appsv1.Resource("deployments"), "update", 1))
}

// capture_evidence's evidence goes with its result and is never kept as
// undo data; its undo does nothing. quarantine_pod's result says which
// labels it took off, the undo a person needs, since the healer never
// undoes it.
func TestEvidenceAndQuarantineThroughTheExecutor(t *testing.T) {
	f := setup(t)
	rs := &appsv1.ReplicaSet{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-7d9f", Namespace: "shop", UID: "rs-1"},
		Spec:       appsv1.ReplicaSetSpec{Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}}},
	}
	yes := true
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-1", Namespace: "shop", UID: "p-1",
			Labels:          map[string]string{"app": "checkout", remedy.PatientLabel: "checkout"},
			OwnerReferences: []metav1.OwnerReference{{APIVersion: "apps/v1", Kind: "ReplicaSet", Name: "checkout-7d9f", UID: "rs-1", Controller: &yes}}},
		Spec:   corev1.PodSpec{Containers: []corev1.Container{{Name: "app", Image: "checkout:v2"}}},
		Status: corev1.PodStatus{ContainerStatuses: []corev1.ContainerStatus{{Name: "app", Image: "checkout:v2", ImageID: "checkout@sha256:abc"}}},
	}
	cs := fake.NewClientset(rs, pod)
	f.e.cfg.Remedies = remedy.Catalogue(cs, patients.Set{"checkout": {"shop"}})
	with := func(name string) func(*healsv1.TreatmentStep) {
		return func(s *healsv1.TreatmentStep) {
			s.Remedy = name
			s.Params, _ = structpb.NewStruct(map[string]any{"workload": "pod/checkout-1"})
		}
	}

	r := f.send(t, with("capture_evidence"))
	if r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("capture: %v", r)
	}
	pods := r.GetEvidence().GetFields()["pods"].GetListValue().GetValues()
	if len(pods) != 1 {
		t.Fatalf("evidence: %v", r.GetEvidence())
	}
	img := pods[0].GetStructValue().GetFields()["images"].GetListValue().GetValues()[0].GetStructValue().GetFields()
	if img["image_id"].GetStringValue() != "checkout@sha256:abc" {
		t.Fatalf("image digest: %v", img)
	}
	f.e.mu.Lock()
	kept := f.e.undo[r.GetUndoRef()].undo
	f.e.mu.Unlock()
	if c, ok := kept.(remedy.Captured); !ok || c.Evidence != nil {
		t.Fatalf("the undo store keeps %#v", kept)
	}
	undo := func(s *healsv1.TreatmentStep) {
		s.Remedy, s.Action, s.UndoRef, s.StepIndex = "capture_evidence", healsv1.Action_ACTION_ROLLBACK, r.GetUndoRef(), 1000
	}
	if got := f.send(t, undo); got.GetOutcome() != healsv1.Outcome_OUTCOME_ROLLED_BACK {
		t.Fatalf("undo of a capture: %v", got)
	}

	q := f.send(t, with("quarantine_pod"))
	if q.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED || !strings.Contains(q.GetDetail(), `{"app":"checkout"}`) || q.GetEvidence() != nil {
		t.Fatalf("quarantine: %v", q)
	}
	got, _ := cs.CoreV1().Pods("shop").Get(context.Background(), "checkout-1", metav1.GetOptions{})
	if _, has := got.Labels["app"]; has || got.Labels[remedy.QuarantineLabel] == "" {
		t.Fatalf("labels after quarantine: %v", got.Labels)
	}
}

// timed waits longer than the executor's RunTimeout but within its own.
type timed struct{ counter }

func (*timed) RunTimeout() time.Duration { return time.Second }
func (c *timed) Apply(ctx context.Context, t remedy.Target) (remedy.Undo, error) {
	select {
	case <-time.After(300 * time.Millisecond):
		return c.counter.Apply(ctx, t)
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// A remedy that needs a longer deadline (an isolation waiting for its
// network plugin) gets it; the others keep the executor's.
func TestARemedyMayAskForALongerDeadline(t *testing.T) {
	f := setup(t)
	f.e.cfg.Remedies["count"] = &timed{}
	if r := f.send(t, nil); r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("a timed remedy was cut at the executor's deadline: %v", r)
	}
	f.c.slow = true
	f.e.cfg.Remedies["count"] = f.c
	if r := f.send(t, nil); r != nil {
		t.Fatalf("an untimed remedy past its deadline must have an unknown outcome, got %v", r)
	}
}
