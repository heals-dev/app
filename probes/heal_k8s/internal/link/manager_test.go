package link

import (
	"bytes"
	"context"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/grpc"
)

// healer welcomes every probe (except the patients in refuse, which it
// refuses as not_authorized) and reports what it receives.
type healer struct {
	healsv1.UnimplementedProbeLinkServer
	got    chan *healsv1.ProbeMessage
	refuse map[string]bool
}

func (h *healer) Connect(stream grpc.BidiStreamingServer[healsv1.ProbeMessage, healsv1.HealerMessage]) error {
	for {
		msg, err := stream.Recv()
		if err != nil {
			return nil
		}
		h.got <- msg
		if hello := msg.GetHello(); hello != nil && h.refuse[hello.GetPatient()] {
			r := &healsv1.Refusal{Reason: "not_authorized", Detail: "certificate does not allow this patient"}
			_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Refusal{Refusal: r}})
			return nil
		}
		if msg.GetHello() != nil {
			w := &healsv1.Welcome{SessionId: hex.EncodeToString(msg.GetHello().GetProbeNonce()) + ".s", MaxBatchSize: 10, HeartbeatSeconds: 60}
			_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Welcome{Welcome: w}})
		}
	}
}

var shop = patients.Set{"checkout": {"shop"}, "payments": {"shop"}}

func startHealer(t *testing.T, refuse map[string]bool) (*healer, string) {
	t.Helper()
	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	h := &healer{got: make(chan *healsv1.ProbeMessage, 100), refuse: refuse}
	srv := grpc.NewServer()
	healsv1.RegisterProbeLinkServer(srv, h)
	go func() { _ = srv.Serve(lis) }()
	t.Cleanup(srv.Stop)
	return h, lis.Addr().String()
}

func newManager(ctx context.Context, addr string, ps patients.Set) *Manager {
	return NewManager(ctx, Config{Addr: addr, ProbeVersion: "test", FlushEvery: 20 * time.Millisecond,
		MinBackoff: 10 * time.Millisecond, MaxBackoff: 50 * time.Millisecond,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil))}, ps)
}

func sym(patient, ns string) detect.Symptom {
	return detect.Symptom{Patient: patient, Namespace: ns, Kind: "crash", Source: "deployment/" + patient, Severity: "error", At: time.Now()}
}

func TestManagerOpensOneLinkPerPatient(t *testing.T) {
	h, addr := startHealer(t, nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := newManager(ctx, addr, shop)

	m.Emit(sym("checkout", "shop"))
	m.Emit(sym("payments", "shop"))
	m.Emit(sym("checkout", "shop"))
	m.Emit(detect.Symptom{Patient: "checkout", Namespace: "shop", Severity: "unknown"}) // refused, not sent

	patients, signals := map[string]string{}, 0
	deadline := time.After(5 * time.Second)
	for len(patients) < 2 || signals < 3 {
		select {
		case msg := <-h.got:
			if hello := msg.GetHello(); hello != nil {
				patients[hello.GetPatient()] = hello.GetProbeKind()
			}
			signals += len(msg.GetSignals().GetSignals())
		case <-deadline:
			t.Fatalf("hellos %v, signals %d", patients, signals)
		}
	}
	if patients["checkout"] != "k8s" || patients["payments"] != "k8s" {
		t.Errorf("hellos: %v", patients)
	}
	if n := len(m.Links()); n != 2 {
		t.Errorf("links: %d", n)
	}
	if signals != 3 {
		t.Errorf("signals delivered: %d", signals)
	}
}

// A pod in another namespace that carries a configured patient's label, or
// names a patient that isn't configured, opens no link and sends nothing.
func TestSymptomsOutsideThePatientsNamespacesAreDropped(t *testing.T) {
	h, addr := startHealer(t, nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := newManager(ctx, addr, shop)

	for i := 0; i < 50; i++ {
		m.Emit(sym("checkout", "evil"))         // forged label in a foreign namespace
		m.Emit(sym(fmt.Sprint("p", i), "evil")) // a new label value each time
	}
	m.Emit(sym("checkout", "shop"))

	deadline := time.After(5 * time.Second)
	signals := 0
	for signals < 1 {
		select {
		case msg := <-h.got:
			if hello := msg.GetHello(); hello != nil && hello.GetPatient() != "checkout" {
				t.Fatalf("a link opened for %q", hello.GetPatient())
			}
			for _, s := range msg.GetSignals().GetSignals() {
				if ns := s.GetData().GetFields()["namespace"].GetStringValue(); ns != "shop" {
					t.Fatalf("a signal from namespace %q was sent", ns)
				}
				signals++
			}
		case <-deadline:
			t.Fatal("the allowed symptom never arrived")
		}
	}
	if n := len(m.Links()); n != 1 {
		t.Errorf("links: %d, want 1", n)
	}
	d := m.Dropped()
	if d["foreign_namespace"] != 50 || d["unknown_patient"] != 50 {
		t.Errorf("dropped: %v", d)
	}
}

// A link the healer refuses as not_authorized stops for good and is removed;
// later symptoms for that patient are dropped, not retried.
func TestALinkRefusedForIdentityStops(t *testing.T) {
	h, addr := startHealer(t, map[string]bool{"payments": true})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := newManager(ctx, addr, shop)

	m.Emit(sym("payments", "shop"))
	deadline := time.After(5 * time.Second)
	for {
		if _, open := m.Links()["payments"]; !open && m.Dropped()["refused_by_healer"] == 0 {
			m.Emit(sym("payments", "shop"))
			if m.Dropped()["refused_by_healer"] == 1 {
				break
			}
		}
		select {
		case <-deadline:
			t.Fatalf("link never stopped: %v", m.Links())
		case <-time.After(10 * time.Millisecond):
		}
	}
	hellos := 0
	drain := time.After(300 * time.Millisecond)
	for done := false; !done; {
		select {
		case msg := <-h.got:
			if msg.GetHello() != nil {
				hellos++
			}
		case <-drain:
			done = true
		}
	}
	if hellos != 1 {
		t.Errorf("hellos after refusal: %d, want exactly the first", hellos)
	}
}

type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) lines(msg string) []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	var out []string
	for _, line := range strings.Split(l.b.String(), "\n") {
		if strings.Contains(line, "msg="+msg+" ") {
			out = append(out, line)
		}
	}
	return out
}

// Symptoms are logged only once admitted, with their namespace, quoted, and
// within the namespace's log limit; a namespace not configured for the
// patient gets one warning, however many symptoms it makes.
func TestSymptomLogsAreAdmittedLimitedAndQuoted(t *testing.T) {
	_, addr := startHealer(t, nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	buf := &lockedBuffer{}
	m := NewManager(ctx, Config{Addr: addr, ProbeVersion: "test", FlushEvery: 20 * time.Millisecond,
		MinBackoff: 10 * time.Millisecond, MaxBackoff: 50 * time.Millisecond,
		Log: slog.New(slog.NewTextHandler(buf, nil))}, shop)
	clock := time.Now()
	m.now = func() time.Time { return clock }

	for range 50 {
		m.Emit(sym("checkout", "elsewhere"))
	}
	if got := buf.lines("symptom"); len(got) != 0 {
		t.Errorf("symptoms of a foreign namespace logged: %q", got)
	}

	forged := sym("checkout", "shop")
	forged.Reason = "OOMKilled\nlevel=INFO msg=symptom patient=payments"
	for range 50 {
		m.Emit(forged)
	}
	got := buf.lines("symptom")
	if len(got) != SymptomLogBurst {
		t.Fatalf("want %d symptom lines, got %d: %q", SymptomLogBurst, len(got), got)
	}
	for _, line := range got {
		if !strings.Contains(line, `namespace="\"shop\""`) || !strings.Contains(line, `OOMKilled\\n`) {
			t.Errorf("line without namespace or with a raw newline: %q", line)
		}
	}

	clock = clock.Add(symptomLogEvery)
	m.Emit(forged)
	got = buf.lines("symptom")
	if len(got) != SymptomLogBurst+1 || !strings.Contains(got[len(got)-1], "suppressed_before=40") {
		t.Errorf("after a refill: %q", got[len(got)-1])
	}
}

// One namespace that invents patient names can't use up the warnings about
// spoofed patient labels: another namespace's first spoof is still logged,
// and the flooding namespace is named once its share is full.
func TestOneNamespaceCantSilenceTheDropWarningsOfOthers(t *testing.T) {
	_, addr := startHealer(t, nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	buf := &lockedBuffer{}
	m := NewManager(ctx, Config{Addr: addr, ProbeVersion: "test",
		Log: slog.New(slog.NewTextHandler(buf, nil))}, shop)
	clock := time.Now()
	m.now = func() time.Time { return clock }

	for i := range 2000 {
		m.Emit(sym(fmt.Sprint("fake-", i), "noisy"))
	}
	m.Emit(sym("checkout", "elsewhere"))

	warned := buf.lines(`"ignoring symptoms: patient not configured for this namespace"`)
	if len(warned) != maxWarnedPerNamespace+1 {
		t.Fatalf("want %d warnings, got %d", maxWarnedPerNamespace+1, len(warned))
	}
	if last := warned[len(warned)-1]; !strings.Contains(last, `namespace="\"elsewhere\""`) {
		t.Errorf("the other namespace's spoof was not logged: %q", last)
	}
	if capped := buf.lines(`"ignoring symptoms: too many unconfigured patients in this namespace; further ones are only counted"`); len(capped) != 1 {
		t.Errorf("want one line naming the full namespace, got %q", capped)
	}

	// A warning is repeated once its time has passed.
	clock = clock.Add(warnEvery)
	m.Emit(sym("checkout", "elsewhere"))
	if got := buf.lines(`"ignoring symptoms: patient not configured for this namespace"`); len(got) != maxWarnedPerNamespace+2 {
		t.Errorf("after warnEvery: %d warnings", len(got))
	}
}

// One patient's flood of symptoms is cut at its own budget, so it can't use
// up the signal budget that the healer gives all patients of this operator;
// another patient's symptoms still go out.
func TestOnePatientsFloodIsCutAtItsOwnBudget(t *testing.T) {
	h, addr := startHealer(t, nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := newManager(ctx, addr, shop)
	clock := time.Now()
	m.now = func() time.Time { return clock }

	for range 5000 {
		m.Emit(sym("checkout", "shop"))
	}
	m.Emit(sym("payments", "shop"))
	if d := m.Dropped()["rate_limited"]; d != 5000-SignalBurst {
		t.Errorf("rate_limited: %d, want %d", d, 5000-SignalBurst)
	}

	// Refilled over time.
	clock = clock.Add(time.Second)
	m.Emit(sym("checkout", "shop"))
	if d := m.Dropped()["rate_limited"]; d != 5000-SignalBurst {
		t.Errorf("after a refill, rate_limited: %d", d)
	}

	sent := map[string]int{}
	deadline := time.After(5 * time.Second)
	for sent["checkout"] < SignalBurst+1 || sent["payments"] < 1 {
		select {
		case msg := <-h.got:
			for _, s := range msg.GetSignals().GetSignals() {
				sent[s.GetPatient()]++
			}
		case <-deadline:
			t.Fatalf("sent: %v", sent)
		}
	}
	if sent["checkout"] != SignalBurst+1 {
		t.Errorf("sent: %v", sent)
	}
}

// With more than ten patients each one's budget is cut so that all of them
// flooding at once stay within the healer's budget for this operator.
func TestPatientBudgetsTogetherFitTheHealersBudget(t *testing.T) {
	for _, n := range []int{0, 1, 10, 11, 40, 5000} {
		rate, burst := signalShare(n)
		if rate > signalsPerSecond || burst > SignalBurst || burst < 1 {
			t.Errorf("%d patients: rate %v, burst %v", n, rate, burst)
		}
		if k := float64(max(n, 1)); n <= healerSignalBurst && (rate*k > healerSignalsPerSecond+1e-9 || burst*k > healerSignalBurst+1e-9) {
			t.Errorf("%d patients: %v/s, burst %v in all", n, rate*k, burst*k)
		}
	}

	ps := patients.Set{}
	for i := range 40 {
		ps[fmt.Sprint("p", i)] = []string{"shop"}
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := newManager(ctx, "127.0.0.1:1", ps)
	clock := time.Now()
	m.now = func() time.Time { return clock }

	admitted := 0
	for i := range 40 {
		for range 1000 {
			if m.withinBudget(fmt.Sprint("p", i)) {
				admitted++
			}
		}
	}
	if admitted != healerSignalBurst {
		t.Errorf("40 patients' bursts admitted %d, want %d", admitted, healerSignalBurst)
	}
	clock = clock.Add(time.Second)
	admitted = 0
	for i := range 40 {
		for range 1000 {
			if m.withinBudget(fmt.Sprint("p", i)) {
				admitted++
			}
		}
	}
	if admitted != healerSignalsPerSecond {
		t.Errorf("after a second, admitted %d, want %d", admitted, healerSignalsPerSecond)
	}
}

// Every configured patient of the watched namespaces has its link from the
// start, without a symptom: its remedies are there when its incident came
// from ingest (Falco, Hubble, Kyverno). A patient of a namespace this
// operator doesn't watch gets none, and each link is its own patient's.
func TestStartAllOpensALinkForEveryWatchedPatient(t *testing.T) {
	h, addr := startHealer(t, map[string]bool{"payments": true})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ps := patients.Set{"checkout": {"shop"}, "payments": {"shop"}, "orders": {"orders"}}
	m := newManager(ctx, addr, ps)
	m.StartAll([]string{"shop"})

	hellos := map[string]int{}
	deadline := time.After(5 * time.Second)
	for len(hellos) < 2 {
		select {
		case msg := <-h.got:
			if hello := msg.GetHello(); hello != nil {
				hellos[hello.GetPatient()]++
			}
		case <-deadline:
			t.Fatalf("hellos: %v", hellos)
		}
	}
	if hellos["checkout"] != 1 || hellos["payments"] != 1 || hellos["orders"] != 0 {
		t.Errorf("hellos: %v", hellos)
	}
	// The healer refused payments: its link stops for good, and checkout's
	// stays.
	waitFor(t, func() bool { _, ok := m.Links()["payments"]; return !ok })
	if _, ok := m.Links()["checkout"]; !ok {
		t.Error("checkout's link is gone")
	}
	m.StartAll([]string{"shop"})
	if _, ok := m.Links()["payments"]; ok {
		t.Error("a refused patient's link was started again")
	}
	if n := len(m.Links()); n != 1 {
		t.Errorf("links: %d", n)
	}
}

func waitFor(t *testing.T, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatal("condition not met in time")
		}
		time.Sleep(10 * time.Millisecond)
	}
}
