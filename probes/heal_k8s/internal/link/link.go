// Package link streams one patient's signals to the healer over the AFAIK
// probe protocol (docs/14-protocol.md): dial out, Hello, wait for Welcome,
// then batches and heartbeats. A bounded buffer holds signals while the healer
// is unreachable; when it is full the oldest are dropped and counted, and the
// count goes out with the next batch.
//
// Phase 1: plaintext to a healer on a trusted network. mTLS comes with probe
// identities.
package link

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math/rand/v2"
	"sync"
	"time"

	afaikv1 "github.com/interposed/afaik/protocol/gen/go/afaik/v1"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// ProtocolVersion is the probe protocol version this link speaks.
const ProtocolVersion = "1.0"

// Config for one patient's link.
type Config struct {
	Addr         string
	Patient      string
	ProbeVersion string
	MaxBuffer    int           // default 1000
	FlushEvery   time.Duration // default 500ms
	MinBackoff   time.Duration // default 500ms
	MaxBackoff   time.Duration // default 30s
	Log          *slog.Logger
}

// Link is one patient's connection to the healer.
type Link struct {
	cfg Config

	mu        sync.Mutex
	buf       []*afaikv1.Signal
	dropped   uint64
	status    string
	sessionID string
	sent      uint64
}

var errRefused = errors.New("refused by healer")

// New returns a link; call Run to connect.
func New(cfg Config) *Link {
	if cfg.MaxBuffer <= 0 {
		cfg.MaxBuffer = 1000
	}
	if cfg.FlushEvery <= 0 {
		cfg.FlushEvery = 500 * time.Millisecond
	}
	if cfg.MinBackoff <= 0 {
		cfg.MinBackoff = 500 * time.Millisecond
	}
	if cfg.MaxBackoff <= 0 {
		cfg.MaxBackoff = 30 * time.Second
	}
	if cfg.Log == nil {
		cfg.Log = slog.Default()
	}
	return &Link{cfg: cfg, status: "disconnected"}
}

// Enqueue buffers a signal, dropping the oldest when the buffer is full.
func (l *Link) Enqueue(s *afaikv1.Signal) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.buf = append(l.buf, s)
	if over := len(l.buf) - l.cfg.MaxBuffer; over > 0 {
		l.buf = l.buf[over:]
		l.dropped += uint64(over)
	}
}

// Stats reports the link's state.
type Stats struct {
	Status   string
	Session  string
	Buffered int
	Dropped  uint64
	Sent     uint64
}

// Stats returns a snapshot.
func (l *Link) Stats() Stats {
	l.mu.Lock()
	defer l.mu.Unlock()
	return Stats{Status: l.status, Session: l.sessionID, Buffered: len(l.buf), Dropped: l.dropped, Sent: l.sent}
}

// Run connects and keeps reconnecting until ctx is done.
func (l *Link) Run(ctx context.Context) {
	backoff := l.cfg.MinBackoff
	for ctx.Err() == nil {
		err := l.session(ctx)
		l.setStatus("disconnected", "")
		if ctx.Err() != nil {
			return
		}
		wait := backoff
		if errors.Is(err, errRefused) {
			wait = l.cfg.MaxBackoff
		} else if err == nil {
			backoff = l.cfg.MinBackoff
		}
		l.cfg.Log.Debug("healer link down", "patient", l.cfg.Patient, "err", err, "retry_in", wait)
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait + time.Duration(rand.Int64N(int64(wait)/4+1))):
		}
		backoff = min(backoff*2, l.cfg.MaxBackoff)
	}
}

func (l *Link) session(ctx context.Context) error {
	l.setStatus("connecting", "")
	conn, err := grpc.NewClient(l.cfg.Addr, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return err
	}
	defer conn.Close()

	sctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stream, err := afaikv1.NewProbeLinkClient(conn).Connect(sctx)
	if err != nil {
		return err
	}

	hello := &afaikv1.Hello{Patient: l.cfg.Patient, ProbeKind: "k8s", ProbeVersion: l.cfg.ProbeVersion, ProtocolVersion: ProtocolVersion}
	if err := stream.Send(&afaikv1.ProbeMessage{Body: &afaikv1.ProbeMessage_Hello{Hello: hello}}); err != nil {
		return err
	}

	first, err := stream.Recv()
	if err != nil {
		return err
	}
	if r := first.GetRefusal(); r != nil {
		l.cfg.Log.Warn("healer refused this probe", "patient", l.cfg.Patient, "reason", r.GetReason(), "detail", r.GetDetail())
		return errRefused
	}
	w := first.GetWelcome()
	if w == nil {
		return fmt.Errorf("expected Welcome, got %T", first.GetBody())
	}
	l.setStatus("ready", w.GetSessionId())

	maxBatch := int(w.GetMaxBatchSize())
	if maxBatch <= 0 {
		maxBatch = 500
	}
	hb := time.Duration(max(w.GetHeartbeatSeconds(), 1)) * time.Second

	recvErr := make(chan error, 1)
	go func() {
		for {
			if _, err := stream.Recv(); err != nil {
				recvErr <- err
				return
			}
		}
	}()

	flush := time.NewTicker(l.cfg.FlushEvery)
	defer flush.Stop()
	beat := time.NewTicker(hb)
	defer beat.Stop()

	for {
		select {
		case <-ctx.Done():
			_ = stream.CloseSend()
			return ctx.Err()
		case err := <-recvErr:
			return err
		case <-beat.C:
			msg := &afaikv1.ProbeMessage{Body: &afaikv1.ProbeMessage_Heartbeat{Heartbeat: &afaikv1.Heartbeat{At: timestamppb.Now()}}}
			if err := stream.Send(msg); err != nil {
				return err
			}
		case <-flush.C:
			if err := l.flush(stream, maxBatch); err != nil {
				return err
			}
		}
	}
}

func (l *Link) flush(stream grpc.BidiStreamingClient[afaikv1.ProbeMessage, afaikv1.HealerMessage], maxBatch int) error {
	for {
		batch, dropped := l.take(maxBatch)
		if len(batch) == 0 && dropped == 0 {
			return nil
		}
		msg := &afaikv1.ProbeMessage{Body: &afaikv1.ProbeMessage_Signals{Signals: &afaikv1.SignalBatch{Signals: batch, Dropped: dropped}}}
		if err := stream.Send(msg); err != nil {
			l.putBack(batch, dropped)
			return err
		}
		l.mu.Lock()
		l.sent += uint64(len(batch))
		l.mu.Unlock()
	}
}

func (l *Link) take(n int) ([]*afaikv1.Signal, uint64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	n = min(n, len(l.buf))
	batch := append([]*afaikv1.Signal(nil), l.buf[:n]...)
	l.buf = l.buf[n:]
	dropped := l.dropped
	l.dropped = 0
	return batch, dropped
}

// putBack returns an unsent batch to the front of the buffer.
func (l *Link) putBack(batch []*afaikv1.Signal, dropped uint64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.buf = append(batch, l.buf...)
	l.dropped += dropped
	if over := len(l.buf) - l.cfg.MaxBuffer; over > 0 {
		l.buf = l.buf[over:]
		l.dropped += uint64(over)
	}
}

func (l *Link) setStatus(status, session string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.status, l.sessionID = status, session
}
