package probelink

import (
	"context"
	"net"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/grpc"
	"google.golang.org/protobuf/proto"
)

// treatHealer welcomes the probe, sends one treatment, and reports the Hello
// and the result it gets back.
type treatHealer struct {
	healsv1.UnimplementedProbeLinkServer
	hello  chan *healsv1.Hello
	result chan *healsv1.TreatmentResult
}

func (h *treatHealer) Connect(stream grpc.BidiStreamingServer[healsv1.ProbeMessage, healsv1.HealerMessage]) error {
	for {
		msg, err := stream.Recv()
		if err != nil {
			return nil
		}
		if hello := msg.GetHello(); hello != nil {
			h.hello <- hello
			w := &healsv1.Welcome{SessionId: sessionFor(msg.GetHello(), "s-t"), MaxBatchSize: 10, HeartbeatSeconds: 60, ProtocolVersion: "1.2"}
			_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Welcome{Welcome: w}})
			req := &healsv1.TreatmentRequest{Envelope: &healsv1.SignedEnvelope{KeyId: "k"}}
			_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Treatment{Treatment: req}})
		}
		if r := msg.GetTreatmentResult(); r != nil {
			h.result <- r
		}
	}
}

func TestTreatmentsRunAndResultsGoBack(t *testing.T) {
	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	h := &treatHealer{hello: make(chan *healsv1.Hello, 2), result: make(chan *healsv1.TreatmentResult, 2)}
	srv := grpc.NewServer()
	healsv1.RegisterProbeLinkServer(srv, h)
	go func() { _ = srv.Serve(lis) }()
	t.Cleanup(srv.Stop)

	cfg := testConfig(lis.Addr().String())
	cfg.Remedies = []*healsv1.RemedyDescriptor{{Name: "rollback_rollout", Level: 2}}
	cfg.Treat = func(_ context.Context, patient, session string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
		return &healsv1.TreatmentResult{TreatmentId: patient + "/" + session + "/" + env.GetKeyId(), Outcome: healsv1.Outcome_OUTCOME_APPLIED}
	}
	runLink(t, cfg)

	select {
	case hello := <-h.hello:
		if len(hello.GetRemedies()) != 1 || hello.GetRemedies()[0].GetName() != "rollback_rollout" {
			t.Fatalf("Hello remedies: %v", hello.GetRemedies())
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no Hello")
	}
	select {
	case r := <-h.result:
		// The executor learns the session the step arrived on (Welcome's).
		if !strings.HasPrefix(r.GetTreatmentId(), "checkout/") || !strings.HasSuffix(r.GetTreatmentId(), ".s-t/k") || r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
			t.Fatalf("result: %v", r)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no treatment result")
	}
}

func TestWithoutAnExecutorTreatmentsAreRefused(t *testing.T) {
	l := New(testConfig("unused"))
	if r := l.treat(context.Background(), "s", &healsv1.SignedEnvelope{}); r.GetOutcome() != healsv1.Outcome_OUTCOME_REJECTED {
		t.Fatalf("got %v", r)
	}
}

// Past MaxTreatments a step is refused inline (no goroutine per refusal), and
// steps still running when the session ends never block on a gone reader.
func TestTreatmentsAreBoundedAndNeverBlockAfterTheSession(t *testing.T) {
	release := make(chan struct{})
	var running atomic.Int32
	var peak atomic.Int32
	cfg := testConfig("unused")
	cfg.Treat = func(_ context.Context, _, _ string, _ *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
		n := running.Add(1)
		for {
			p := peak.Load()
			if n <= p || peak.CompareAndSwap(p, n) {
				break
			}
		}
		<-release
		running.Add(-1)
		return &healsv1.TreatmentResult{Outcome: healsv1.Outcome_OUTCOME_APPLIED}
	}
	l := New(cfg)
	sctx, cancel := context.WithCancel(context.Background())
	results := make(chan *healsv1.TreatmentResult, 8)
	before := runtime.NumGoroutine()

	refused := refusedSteps{}
	for i := range 10 {
		step := &healsv1.TreatmentStep{TreatmentId: "t-over", StepIndex: 3, Nonce: []byte{byte(i)}}
		payload, _ := proto.Marshal(step)
		if err := l.dispatch(sctx, "s", refused, &healsv1.SignedEnvelope{Payload: payload}, results); err != nil {
			t.Fatal(err)
		}
	}
	if l.running() != MaxTreatments {
		t.Fatalf("running: got %d, want %d", l.running(), MaxTreatments)
	}
	if g := runtime.NumGoroutine() - before; g > MaxTreatments {
		t.Fatalf("%d goroutines for 10 requests; refusals must not start any", g)
	}
	for range 6 {
		select {
		case r := <-results:
			if r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_RATE_LIMITED || r.GetTreatmentId() != "t-over" || r.GetStepIndex() != 3 {
				t.Fatalf("refusal: %v", r)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("refusal not answered")
		}
	}

	// The session ends with nobody reading results: the running steps finish
	// and free their slots instead of blocking forever.
	cancel()
	close(release)
	deadline := time.Now().Add(3 * time.Second)
	for l.running() != 0 {
		if time.Now().After(deadline) {
			t.Fatalf("slots never freed: %d running", l.running())
		}
		time.Sleep(10 * time.Millisecond)
	}
	if peak.Load() > MaxTreatments {
		t.Fatalf("peak %d > %d", peak.Load(), MaxTreatments)
	}
}

// A step whose outcome is unknown (Treat returns nil) is not answered, and
// its slot is given back.
func TestAStepWithAnUnknownOutcomeIsNotAnswered(t *testing.T) {
	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	h := &treatHealer{hello: make(chan *healsv1.Hello, 2), result: make(chan *healsv1.TreatmentResult, 2)}
	srv := grpc.NewServer()
	healsv1.RegisterProbeLinkServer(srv, h)
	go func() { _ = srv.Serve(lis) }()
	t.Cleanup(srv.Stop)

	cfg := testConfig(lis.Addr().String())
	var ran atomic.Int32
	cfg.Treat = func(context.Context, string, string, *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
		ran.Add(1)
		return nil
	}
	l := runLink(t, cfg)
	waitStatus(t, l, "ready")
	deadline := time.Now().Add(5 * time.Second)
	for (ran.Load() == 0 || l.running() != 0) && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if ran.Load() != 1 || l.running() != 0 {
		t.Fatalf("ran %d, running %d", ran.Load(), l.running())
	}
	select {
	case r := <-h.result:
		t.Fatalf("answered: %v", r)
	case <-time.After(200 * time.Millisecond):
	}
}

// A step refused past MaxTreatments was never checked, so its nonce isn't
// spent: sent again in the session it is a replay, never run. Past
// MaxRefused such steps the session ends.
func TestAStepRefusedInFlightNeverRunsLater(t *testing.T) {
	release := make(chan struct{})
	var ran atomic.Int32
	cfg := testConfig("unused")
	cfg.Treat = func(_ context.Context, _, _ string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
		ran.Add(1)
		<-release
		return &healsv1.TreatmentResult{Outcome: healsv1.Outcome_OUTCOME_APPLIED}
	}
	l := New(cfg)
	sctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	results := make(chan *healsv1.TreatmentResult, 8)
	refused := refusedSteps{}
	env := func(i int) *healsv1.SignedEnvelope {
		payload, _ := proto.Marshal(&healsv1.TreatmentStep{TreatmentId: "t", StepIndex: uint32(i), Nonce: []byte{byte(i)}})
		return &healsv1.SignedEnvelope{Payload: payload}
	}
	for i := range MaxTreatments + 1 {
		if err := l.dispatch(sctx, "s", refused, env(i), results); err != nil {
			t.Fatal(err)
		}
	}
	if r := <-results; r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_RATE_LIMITED || r.GetStepIndex() != MaxTreatments {
		t.Fatalf("refusal: %v", r)
	}

	// The slots free up; the refused envelope comes again.
	close(release)
	for l.running() != 0 {
		time.Sleep(5 * time.Millisecond)
	}
	for range MaxTreatments {
		<-results
	}
	if err := l.dispatch(sctx, "s", refused, env(MaxTreatments), results); err != nil {
		t.Fatal(err)
	}
	if r := <-results; r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_REPLAY {
		t.Fatalf("sent again: %v", r)
	}
	if n := ran.Load(); n != MaxTreatments {
		t.Fatalf("ran %d steps, want %d", n, MaxTreatments)
	}

	// Past MaxRefused refused steps the session ends.
	full := refusedSteps{}
	for i := range MaxRefused {
		full[[32]byte{byte(i), byte(i >> 8)}] = struct{}{}
	}
	for range MaxTreatments {
		l.slots <- struct{}{}
	}
	if err := l.dispatch(sctx, "s", full, env(99), results); err != errTooManyRefused {
		t.Fatalf("past MaxRefused: %v", err)
	}
}

// floodHealer welcomes the probe and then sends heartbeats without end.
type floodHealer struct {
	healsv1.UnimplementedProbeLinkServer
	hellos atomic.Int32
}

func (h *floodHealer) Connect(stream grpc.BidiStreamingServer[healsv1.ProbeMessage, healsv1.HealerMessage]) error {
	msg, err := stream.Recv()
	if err != nil || msg.GetHello() == nil {
		return nil
	}
	h.hellos.Add(1)
	w := &healsv1.Welcome{SessionId: sessionFor(msg.GetHello(), "s-f"), MaxBatchSize: 10, HeartbeatSeconds: 60, ProtocolVersion: "1.2"}
	if err := stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Welcome{Welcome: w}}); err != nil {
		return nil
	}
	for i := 0; i < 5*MaxInboundPerMinute; i++ {
		if err := stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Heartbeat{Heartbeat: &healsv1.Heartbeat{}}}); err != nil {
			return nil
		}
	}
	<-stream.Context().Done()
	return nil
}

// A healer that sends more than MaxInboundPerMinute messages in a minute
// ends its session: the link reconnects.
func TestAHealerFloodingMessagesIsCutOff(t *testing.T) {
	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	h := &floodHealer{}
	srv := grpc.NewServer()
	healsv1.RegisterProbeLinkServer(srv, h)
	go func() { _ = srv.Serve(lis) }()
	t.Cleanup(srv.Stop)

	runLink(t, testConfig(lis.Addr().String()))
	deadline := time.Now().Add(10 * time.Second)
	for h.hellos.Load() < 2 {
		if time.Now().After(deadline) {
			t.Fatalf("the link never reconnected (%d Hellos)", h.hellos.Load())
		}
		time.Sleep(20 * time.Millisecond)
	}
}
