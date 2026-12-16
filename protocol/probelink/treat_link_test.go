package probelink

import (
	"context"
	"fmt"
	"net"
	"runtime"
	"strings"
	"sync"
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
		// The link labels it with that session too.
		if !strings.HasSuffix(r.GetSessionId(), ".s-t") || !strings.Contains(r.GetTreatmentId(), r.GetSessionId()) {
			t.Fatalf("result session: %q", r.GetSessionId())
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

// resultHealer speaks the protocol version it is given. With treat it sends
// one treatment step (t-1, step 2) after Welcome; with ack it acknowledges
// every result (ResultAck) and every batch. It records the Hello's session and
// every message after it, in order.
type resultHealer struct {
	healsv1.UnimplementedProbeLinkServer
	version    string
	treat, ack bool
	session    chan string
	got        chan *healsv1.ProbeMessage
}

func (h *resultHealer) Connect(stream grpc.BidiStreamingServer[healsv1.ProbeMessage, healsv1.HealerMessage]) error {
	for {
		msg, err := stream.Recv()
		if err != nil {
			return nil
		}
		if hello := msg.GetHello(); hello != nil {
			sid := sessionFor(hello, "s-r")
			h.session <- sid
			w := &healsv1.Welcome{SessionId: sid, MaxBatchSize: 10, HeartbeatSeconds: 60, ProtocolVersion: h.version}
			_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Welcome{Welcome: w}})
			if h.treat {
				payload, _ := proto.Marshal(&healsv1.TreatmentStep{TreatmentId: "t-1", StepIndex: 2, SessionId: sid})
				req := &healsv1.TreatmentRequest{Envelope: &healsv1.SignedEnvelope{Payload: payload}}
				_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Treatment{Treatment: req}})
			}
			continue
		}
		h.got <- msg
		if !h.ack {
			continue
		}
		if r := msg.GetTreatmentResult(); r != nil {
			a := &healsv1.ResultAck{TreatmentId: r.GetTreatmentId(), StepIndex: r.GetStepIndex()}
			_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_ResultAck{ResultAck: a}})
		}
		if b := msg.GetSignals(); b != nil && b.GetBatchId() != 0 {
			_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_BatchAck{BatchAck: &healsv1.BatchAck{BatchId: b.GetBatchId()}}})
		}
	}
}

func startResultHealer(t *testing.T, addr, version string, treat, ack bool) (*resultHealer, string, func()) {
	t.Helper()
	if addr == "" {
		addr = "127.0.0.1:0"
	}
	lis, err := net.Listen("tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	h := &resultHealer{version: version, treat: treat, ack: ack, session: make(chan string, 10), got: make(chan *healsv1.ProbeMessage, 100)}
	srv := grpc.NewServer()
	healsv1.RegisterProbeLinkServer(srv, h)
	go func() { _ = srv.Serve(lis) }()
	var once sync.Once
	stop := func() { once.Do(srv.Stop) }
	t.Cleanup(stop)
	return h, lis.Addr().String(), stop
}

// stepResult answers a step APPLIED, with the step's ids.
func stepResult(env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
	step := &healsv1.TreatmentStep{}
	_ = proto.Unmarshal(env.GetPayload(), step)
	return &healsv1.TreatmentResult{TreatmentId: step.GetTreatmentId(), StepIndex: step.GetStepIndex(), Outcome: healsv1.Outcome_OUTCOME_APPLIED, UndoRef: "u"}
}

func nextSession(t *testing.T, h *resultHealer) string {
	t.Helper()
	select {
	case s := <-h.session:
		return s
	case <-time.After(5 * time.Second):
		t.Fatal("no Hello")
		return ""
	}
}

// nextMsg is the next message the healer got that want accepts.
func nextMsg(t *testing.T, h *resultHealer, want func(*healsv1.ProbeMessage) bool) *healsv1.ProbeMessage {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		select {
		case m := <-h.got:
			if want(m) {
				return m
			}
		case <-deadline:
			t.Fatal("timed out waiting for a message")
			return nil
		}
	}
}

func isResult(m *healsv1.ProbeMessage) bool { return m.GetTreatmentResult() != nil }

func waitUnacked(t *testing.T, l *Link, n int) {
	t.Helper()
	for i := 0; i < 250; i++ {
		if l.Stats().Unacked == n {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("unacked results never became %d (is %d)", n, l.Stats().Unacked)
}

// With a 1.4 healer a result is kept until its ResultAck: one the healer
// doesn't acknowledge is sent again after the reconnect, right after Welcome
// and before the pending batches, unchanged, naming the old session; once
// acknowledged it is forgotten.
func TestAnUnacknowledgedResultIsResentAfterReconnectBeforeBatches(t *testing.T) {
	h1, addr, stop := startResultHealer(t, "", "1.4", true, false)
	cfg := testConfig(addr)
	cfg.Treat = func(_ context.Context, _, _ string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
		return stepResult(env)
	}
	l := runLink(t, cfg)
	old := nextSession(t, h1)
	r := nextMsg(t, h1, isResult).GetTreatmentResult()
	if r.GetSessionId() != old || r.GetTreatmentId() != "t-1" || r.GetStepIndex() != 2 {
		t.Fatalf("result: %v (session %q)", r, old)
	}
	waitUnacked(t, l, 1)
	l.Enqueue(sig("waiting"))
	nextMsg(t, h1, isBatch)
	waitPending(t, l, 1)

	stop()
	waitStatus(t, l, "disconnected")
	h2, _, _ := startResultHealer(t, addr, "1.4", false, true)
	if s := nextSession(t, h2); s == old {
		t.Fatal("same session after reconnect")
	}
	first := nextMsg(t, h2, func(*healsv1.ProbeMessage) bool { return true })
	again := first.GetTreatmentResult()
	if again == nil {
		t.Fatalf("first message after Welcome: %v, want the kept result", first)
	}
	if !proto.Equal(again, r) {
		t.Fatalf("resent %v, want %v unchanged", again, r)
	}
	if b := nextMsg(t, h2, func(*healsv1.ProbeMessage) bool { return true }); b.GetSignals() == nil {
		t.Fatalf("after the result: %v, want the pending batch", b)
	}
	waitUnacked(t, l, 0)
	waitPending(t, l, 0)
}

// A result kept is not sent twice on the session it was sent on.
func TestAKeptResultIsSentOnceASession(t *testing.T) {
	h, addr, _ := startResultHealer(t, "", "1.4", true, false)
	cfg := testConfig(addr)
	cfg.Treat = func(_ context.Context, _, _ string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
		return stepResult(env)
	}
	l := runLink(t, cfg)
	nextSession(t, h)
	nextMsg(t, h, isResult)
	// Another result kept wakes the main loop: only the new one goes out.
	l.keepResult(&healsv1.TreatmentResult{TreatmentId: "t-2", Outcome: healsv1.Outcome_OUTCOME_APPLIED})
	if r := nextMsg(t, h, isResult).GetTreatmentResult(); r.GetTreatmentId() != "t-2" {
		t.Fatalf("sent %v, want only t-2", r)
	}
	select {
	case m := <-h.got:
		if m.GetTreatmentResult() != nil {
			t.Fatalf("sent again: %v", m)
		}
	case <-time.After(200 * time.Millisecond):
	}
	waitUnacked(t, l, 2)
}

// A step that finishes while the link is down, its session gone, is kept
// and sent after the reconnect, naming the session it arrived on.
func TestAResultFinishedWhileDisconnectedIsSentAfterReconnect(t *testing.T) {
	h1, addr, stop := startResultHealer(t, "", "1.4", true, false)
	release := make(chan struct{})
	started := make(chan struct{}, 1)
	cfg := testConfig(addr)
	cfg.Treat = func(_ context.Context, _, _ string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
		started <- struct{}{}
		<-release
		return stepResult(env)
	}
	l := runLink(t, cfg)
	old := nextSession(t, h1)
	<-started
	stop()
	waitStatus(t, l, "disconnected")
	close(release)
	waitUnacked(t, l, 1)

	h2, _, _ := startResultHealer(t, addr, "1.4", false, true)
	nextSession(t, h2)
	r := nextMsg(t, h2, isResult).GetTreatmentResult()
	if r.GetSessionId() != old || r.GetTreatmentId() != "t-1" || r.GetOutcome() != healsv1.Outcome_OUTCOME_APPLIED {
		t.Fatalf("result: %v, want t-1 APPLIED on %q", r, old)
	}
	waitUnacked(t, l, 0)
}

// With a healer before 1.4 nothing is kept: results carry their session and
// go out once, and one that finishes while the link is down is lost, as
// before.
func TestNothingIsKeptWithAnOlderHealer(t *testing.T) {
	h1, addr, stop := startResultHealer(t, "", "1.3", true, false)
	release := make(chan struct{})
	var n atomic.Int32
	cfg := testConfig(addr)
	cfg.Treat = func(_ context.Context, _, _ string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
		if n.Add(1) > 1 {
			<-release
		}
		return stepResult(env)
	}
	l := runLink(t, cfg)
	old := nextSession(t, h1)
	if r := nextMsg(t, h1, isResult).GetTreatmentResult(); r.GetSessionId() != old {
		t.Fatalf("result session %q, want %q", r.GetSessionId(), old)
	}
	if l.Stats().Unacked != 0 {
		t.Fatal("kept a result for a 1.3 healer")
	}
	// A second session's step finishes after it ended: dropped.
	stop()
	waitStatus(t, l, "disconnected")
	h2, _, stop2 := startResultHealer(t, addr, "1.3", true, false)
	nextSession(t, h2)
	for n.Load() < 2 {
		time.Sleep(10 * time.Millisecond)
	}
	stop2()
	waitStatus(t, l, "disconnected")
	close(release)
	for l.running() != 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if l.Stats().Unacked != 0 {
		t.Fatal("kept a result for a 1.3 healer")
	}
	h3, _, _ := startResultHealer(t, addr, "1.3", false, false)
	nextSession(t, h3)
	select {
	case m := <-h3.got:
		if m.GetTreatmentResult() != nil {
			t.Fatalf("a 1.3 healer got a result again: %v", m)
		}
	case <-time.After(300 * time.Millisecond):
	}
}

// resultSink records the results sent on it.
type resultSink struct {
	linkStream
	results []*healsv1.TreatmentResult
}

func (s *resultSink) Send(m *healsv1.ProbeMessage) error {
	if r := m.GetTreatmentResult(); r != nil {
		s.results = append(s.results, r)
	}
	return nil
}

// Kept results are bounded: at most MaxUnackedResults (the oldest given up)
// and none older than MaxUnackedResultAge, checked when one is kept and
// before a resend. An ack forgets its result.
func TestKeptResultsAreBounded(t *testing.T) {
	l := New(testConfig("127.0.0.1:1"))
	l.keepResults = true
	clock := time.Unix(1_000_000, 0)
	l.now = func() time.Time { return clock }
	for i := range MaxUnackedResults + 4 {
		l.keepResult(&healsv1.TreatmentResult{TreatmentId: fmt.Sprintf("t-%d", i), SessionId: "old"})
		clock = clock.Add(time.Second)
	}
	if n := l.Stats().Unacked; n != MaxUnackedResults {
		t.Fatalf("kept %d, want %d", n, MaxUnackedResults)
	}
	s := &resultSink{}
	if err := l.sendUnacked(s, "new"); err != nil {
		t.Fatal(err)
	}
	if len(s.results) != MaxUnackedResults || s.results[0].GetTreatmentId() != "t-4" || s.results[MaxUnackedResults-1].GetTreatmentId() != fmt.Sprintf("t-%d", MaxUnackedResults+3) {
		t.Fatalf("sent %d, first %v", len(s.results), s.results[0])
	}
	l.resultAck(&healsv1.ResultAck{TreatmentId: "t-4"})
	if n := l.Stats().Unacked; n != MaxUnackedResults-1 {
		t.Fatalf("after an ack: %d kept", n)
	}

	// Past the age the old ones are given up before a resend...
	clock = clock.Add(MaxUnackedResultAge - 5*time.Second)
	s = &resultSink{}
	_ = l.sendUnacked(s, "newer")
	// Kept at 5 s to 19 s, now 10 min 15 s: t-5 to t-14 are past the age.
	if len(s.results) != 5 || s.results[0].GetTreatmentId() != "t-15" {
		t.Fatalf("sent %d after aging, first %v", len(s.results), s.results)
	}
	// ...and when another is kept.
	clock = clock.Add(MaxUnackedResultAge)
	l.keepResult(&healsv1.TreatmentResult{TreatmentId: "fresh"})
	if n := l.Stats().Unacked; n != 1 {
		t.Fatalf("kept %d after aging, want only the fresh one", n)
	}
}

// Past MaxUnackedResults a kept refusal is given up before a step that ran.
func TestKeptRefusalsGoFirst(t *testing.T) {
	l := New(testConfig("127.0.0.1:1"))
	l.keepResults = true
	l.keepResult(&healsv1.TreatmentResult{TreatmentId: "ran", Outcome: healsv1.Outcome_OUTCOME_APPLIED})
	for range MaxUnackedResults + 3 {
		l.keepResult(refuseStep(&healsv1.SignedEnvelope{}, healsv1.RejectReason_REJECT_REASON_RATE_LIMITED))
	}
	if n := l.Stats().Unacked; n != MaxUnackedResults || l.unacked[0].res.GetTreatmentId() != "ran" {
		t.Fatalf("kept %d, oldest %v", n, l.unacked[0].res)
	}
}

// A refusal carries the session too, and is kept like any result.
func TestARefusalCarriesItsSession(t *testing.T) {
	l := New(testConfig("unused"))
	results := make(chan *healsv1.TreatmentResult, 8)
	for range MaxTreatments {
		l.slots <- struct{}{}
	}
	payload, _ := proto.Marshal(&healsv1.TreatmentStep{TreatmentId: "t", StepIndex: 1})
	if err := l.dispatch(context.Background(), "s-x", refusedSteps{}, &healsv1.SignedEnvelope{Payload: payload}, results); err != nil {
		t.Fatal(err)
	}
	if r := <-results; r.GetSessionId() != "s-x" || r.GetRejectReason() != healsv1.RejectReason_REJECT_REASON_RATE_LIMITED {
		t.Fatalf("refusal: %v", r)
	}
	l.keepResults = true
	if err := l.dispatch(context.Background(), "s-y", refusedSteps{}, &healsv1.SignedEnvelope{Payload: payload}, results); err != nil {
		t.Fatal(err)
	}
	if l.Stats().Unacked != 1 || l.unacked[0].res.GetSessionId() != "s-y" {
		t.Fatalf("kept: %v", l.unacked)
	}
}

func TestAtLeast(t *testing.T) {
	for v, want := range map[string]bool{"": false, "1.3": false, "1.4": true, "1.10": true, "2.0": true, "1": false, "x.4": false, "1.4.1": true, "0.9": false} {
		if got := atLeast(v, 1, 4); got != want {
			t.Errorf("atLeast(%q): %v, want %v", v, got, want)
		}
	}
}
