package link

import (
	"context"
	"io"
	"log/slog"
	"net"
	"testing"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/grpc"
)

// healer welcomes every probe and reports what it receives.
type healer struct {
	healsv1.UnimplementedProbeLinkServer
	got chan *healsv1.ProbeMessage
}

func (h *healer) Connect(stream grpc.BidiStreamingServer[healsv1.ProbeMessage, healsv1.HealerMessage]) error {
	for {
		msg, err := stream.Recv()
		if err != nil {
			return nil
		}
		h.got <- msg
		if msg.GetHello() != nil {
			w := &healsv1.Welcome{SessionId: "s", MaxBatchSize: 10, HeartbeatSeconds: 60}
			_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Welcome{Welcome: w}})
		}
	}
}

func TestManagerOpensOneLinkPerPatient(t *testing.T) {
	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	h := &healer{got: make(chan *healsv1.ProbeMessage, 100)}
	srv := grpc.NewServer()
	healsv1.RegisterProbeLinkServer(srv, h)
	go func() { _ = srv.Serve(lis) }()
	t.Cleanup(srv.Stop)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := NewManager(ctx, Config{Addr: lis.Addr().String(), ProbeVersion: "test", FlushEvery: 20 * time.Millisecond,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil))})

	sym := func(patient string) detect.Symptom {
		return detect.Symptom{Patient: patient, Kind: "crash", Source: "deployment/" + patient, Severity: "error", At: time.Now()}
	}
	m.Emit(sym("checkout"))
	m.Emit(sym("payments"))
	m.Emit(sym("checkout"))
	m.Emit(detect.Symptom{Patient: "checkout", Severity: "unknown"}) // refused, not sent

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
