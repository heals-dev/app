// Package probelink streams one patient's signals to the healer over the heals
// probe protocol (docs/14-protocol.md): dial out, Hello, wait for Welcome,
// then batches and heartbeats. A bounded buffer holds signals while the healer
// is unreachable; when it is full (MaxBuffer signals or MaxBufferBytes
// encoded) the oldest are dropped and counted, and the count goes out with the
// next batch.
//
// Delivery: when the healer acknowledges batches (protocol 1.2, announced in
// Welcome), each batch carries a batch_id and stays pending until its
// BatchAck. After a reconnect pending batches are sent again, oldest first;
// an ack with retry sends the batch again at the next heartbeat. The healer
// ignores signals it already has. Pending batches are bounded (MaxPending
// batches, MaxPendingBytes encoded): past either the oldest is given up and
// reported as dropped. They live in
// memory, so a restart of the operator loses them.
//
// Treatment results: every result carries the session its step arrived on
// (TreatmentResult.session_id), set here for refusals and remedies alike.
// When the healer acknowledges results (protocol 1.4, announced in Welcome)
// each result is kept, from when it is made, until a ResultAck for its
// treatment and step: one sent on a session that then drops, one that could
// not be sent, and one that finishes while the link is down. After a
// reconnect, right after Welcome and before any batch, the kept results go
// out again, oldest first and unchanged (session_id still the old session);
// the healer takes them only from the same sender, for the same patient.
// Kept results are bounded (MaxUnackedResults, none older than
// MaxUnackedResultAge): past the count a kept refusal is given up first,
// then the oldest result; past the age the oldest. Each is logged. They
// live in memory too. With an older healer nothing is kept: a result goes
// out only on its own session, while it lives, and a lost one is no answer.
//
// With Config.TLS the link uses mutual TLS with the probe-link profile (TLS
// 1.3, hybrid post-quantum key exchange); its certificate names the probe
// (spiffe://heals.dev/patient/<name> for an SDK probe, spiffe://heals.dev/probe/<id> for a multi-patient one). Without it the link is plaintext, which the
// healer only accepts on loopback.
package probelink

import (
	"context"
	crand "crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"math/rand/v2"
	"net"
	"net/netip"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/grpc"
	"google.golang.org/grpc/backoff"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// MaxTreatments is how many treatment steps may be in flight at once. A step
// past it is answered REJECTED (rate_limited) without starting any work. Its
// signature isn't checked, so its nonce isn't spent: the envelope is
// remembered for the session instead, and sent again it is answered as a
// replay, so a step the healer was told didn't run never runs later. Past
// MaxRefused such envelopes in one session the session ends (the link
// reconnects), so what is remembered stays bounded.
const (
	MaxTreatments = 4
	MaxRefused    = 1000
)

// MaxInboundPerMinute is how many messages the healer may send in a minute,
// as in the BEAM probe: past it the session ends and the link reconnects
// with backoff. Each treatment request costs a signature check and a log
// line, so a peer replaying envelopes is cut off.
const MaxInboundPerMinute = 1200

// ProtocolVersion is the probe protocol version this link speaks.
const ProtocolVersion = "1.4"

// Bounds of one connection: connecting (TCP and TLS) and waiting for the
// Welcome each have a deadline; one send to the healer must complete within
// SendTimeout (a healer that stops reading, or withholds flow-control window,
// ends the session like a lost connection, and the link reconnects with
// backoff); a signal over MaxSignalBytes once encoded is dropped and counted
// when it is enqueued; a batch carries at most MaxBatchBytes; a message from
// the healer may be at most MaxRecvBytes (64 KiB, as in the SDKs: nothing
// the healer sends needs more; step params are at most 4 KiB).
const (
	ConnectTimeout = 10 * time.Second
	WelcomeTimeout = 10 * time.Second
	SendTimeout    = 10 * time.Second
	MaxSignalBytes = 64 << 10
	MaxBatchBytes  = 1 << 20
	MaxRecvBytes   = 64 << 10
	// MaxBatchAttempts bounds the sends of one pending batch (the first and
	// the resends after reconnects or retry acks): past it the batch is given
	// up and its signals reported as dropped, as in the SDKs.
	MaxBatchAttempts = 5
	// MaxDataDepth bounds the nesting of a signal's data (Structs and lists);
	// deeper values are cut, as in the SDKs.
	MaxDataDepth = 16
	// Default byte bounds of a link's buffer and of its unacknowledged
	// batches (Config.MaxBufferBytes, Config.MaxPendingBytes).
	MaxBufferBytes  = 4 << 20
	MaxPendingBytes = 8 << 20
)

// Bounds of the treatment results kept until the healer acknowledges them
// (protocol 1.4): at most MaxUnackedResults, each at most MaxUnackedResultAge
// from when it was kept. Past either the oldest is given up.
const (
	MaxUnackedResults   = 16
	MaxUnackedResultAge = 10 * time.Minute
)

// Config for one patient's link.
type Config struct {
	Addr         string
	Patient      string
	ProbeVersion string
	ProbeKind    string        // "sdk-go"
	MaxBuffer    int           // default 1000
	FlushEvery   time.Duration // default 500ms
	MinBackoff   time.Duration // default 500ms
	MaxBackoff   time.Duration // default 30s
	MaxPending   int           // unacknowledged batches kept; default 64
	// Byte bounds of the buffer and of the unacknowledged batches, so many
	// large signals can't hold more memory than many small ones would:
	// default MaxBufferBytes and MaxPendingBytes.
	MaxBufferBytes  int
	MaxPendingBytes int
	SendTimeout     time.Duration // default SendTimeout
	TLS             *tls.Config   // mutual TLS (see ClientTLS); nil means plaintext, loopback only
	Log             *slog.Logger

	// Lookup resolves a plaintext healer's host name (default: the system
	// resolver). Every address it gives must be loopback, and the link dials
	// that address, not the name.
	Lookup func(ctx context.Context, host string) ([]netip.Addr, error)

	// Remedies are announced in Hello; Treat admits and runs a signed step
	// for this link's patient, on the session it arrived on (Welcome's
	// session id: a step issued for another session is a replay; package treat). Without Treat, every
	// treatment is answered as refused. A nil result is not answered: the
	// step's outcome is unknown, and the healer times it out and ends the
	// treatment interrupted.
	Remedies []*healsv1.RemedyDescriptor
	Treat    func(ctx context.Context, patient, session string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult

	// OnRefused, when set, is told each time the healer refuses this link's
	// Hello (reason as in Refusal.reason, e.g. "not_authorized"). Returning
	// true stops the link for good: Run returns and the status is "refused".
	// Without it, or when it returns false, the link retries after MaxBackoff.
	OnRefused func(reason, detail string) (stop bool)
}

// Link is one patient's connection to the healer.
type Link struct {
	cfg Config

	mu        sync.Mutex
	buf       []*healsv1.Signal
	bufBytes  int // encoded size of buf
	dropped   uint64
	status    string
	sessionID string
	sent      uint64

	// Delivery acknowledgements (see the package doc).
	acks      bool
	nextBatch uint64
	pending   map[uint64]*healsv1.SignalBatch
	sizes     map[uint64]int // encoded size of each pending batch
	pendBytes int            // their sum
	resend    map[uint64]bool
	attempts  map[uint64]int // sends of each pending batch

	refusals uint64 // Hellos refused, for the log's rate

	// Treatment results kept until acknowledged (see the package doc), oldest
	// first. keepResults is whether the last healer welcomed acknowledges
	// them; it stays set while the link is down, so a result made then is
	// kept for the next session. resultsReady wakes the session's main loop
	// for a result just kept. now is the clock (a field for tests).
	keepResults  bool
	unacked      []*unackedResult
	resultsReady chan struct{}
	now          func() time.Time

	// slots holds one token for each treatment step running (MaxTreatments).
	slots chan struct{}
}

var errRefused = errors.New("refused by healer")

// refusal is the healer's Refusal of a Hello; it matches errRefused.
type refusal struct{ reason, detail string }

func (r *refusal) Error() string        { return "refused by healer: " + r.reason }
func (r *refusal) Is(target error) bool { return target == errRefused }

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
	if cfg.MaxPending <= 0 {
		cfg.MaxPending = 64
	}
	if cfg.MaxBufferBytes <= 0 {
		cfg.MaxBufferBytes = MaxBufferBytes
	}
	if cfg.MaxPendingBytes <= 0 {
		cfg.MaxPendingBytes = MaxPendingBytes
	}
	if cfg.SendTimeout <= 0 {
		cfg.SendTimeout = SendTimeout
	}
	if cfg.Log == nil {
		cfg.Log = slog.Default()
	}
	return &Link{cfg: cfg, status: "disconnected", nextBatch: 1, pending: map[uint64]*healsv1.SignalBatch{}, sizes: map[uint64]int{}, resend: map[uint64]bool{}, attempts: map[uint64]int{}, slots: make(chan struct{}, MaxTreatments), resultsReady: make(chan struct{}, 1), now: time.Now}
}

// Enqueue buffers a signal, dropping the oldest when the buffer is full. A
// signal over MaxSignalBytes once encoded could never be sent: it is dropped
// and counted here, so it never sits in the buffer while the healer is away.
// A signal with a string that isn't valid UTF-8 is buffered as a copy with
// those bytes made U+FFFD: proto3 can't encode it as it is, and the batch it
// went into would fail on every reconnect.
func (l *Link) Enqueue(s *healsv1.Signal) {
	s = validUTF8(s)
	sz := proto.Size(s)
	l.mu.Lock()
	defer l.mu.Unlock()
	if sz > MaxSignalBytes {
		l.dropped++
		return
	}
	l.buf = append(l.buf, s)
	l.bufBytes += sz
	l.trim()
}

// trim drops the oldest buffered signals past MaxBuffer or MaxBufferBytes.
// Callers hold mu.
func (l *Link) trim() {
	over := 0
	for len(l.buf)-over > l.cfg.MaxBuffer || (l.bufBytes > l.cfg.MaxBufferBytes && over < len(l.buf)) {
		l.bufBytes -= proto.Size(l.buf[over])
		over++
	}
	if over > 0 {
		clear(l.buf[:over])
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
	Pending  int // batches awaiting an ack
	Unacked  int // treatment results awaiting an ack (protocol 1.4)
}

// Stats returns a snapshot.
func (l *Link) Stats() Stats {
	l.mu.Lock()
	defer l.mu.Unlock()
	return Stats{Status: l.status, Session: l.sessionID, Buffered: len(l.buf), Dropped: l.dropped, Sent: l.sent, Pending: len(l.pending), Unacked: len(l.unacked)}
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
		if ref := (*refusal)(nil); errors.As(err, &ref) && l.cfg.OnRefused != nil && l.cfg.OnRefused(ref.reason, ref.detail) {
			l.setStatus("refused", "")
			return
		}
		if errors.Is(err, errRefused) {
			wait = l.cfg.MaxBackoff
		} else if err == nil {
			backoff = l.cfg.MinBackoff
		}
		l.cfg.Log.Debug("healer link down", "patient", l.cfg.Patient, "err", LogError(err), "retry_in", wait)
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
	addr := l.cfg.Addr
	creds := insecure.NewCredentials()
	if l.cfg.TLS != nil {
		creds = credentials.NewTLS(l.cfg.TLS)
	} else {
		target, err := PlaintextTarget(ctx, l.cfg.Addr, l.cfg.Lookup)
		if err != nil {
			return err
		}
		addr = target
	}
	conn, err := grpc.NewClient(addr,
		grpc.WithTransportCredentials(creds),
		grpc.WithConnectParams(grpc.ConnectParams{Backoff: backoff.DefaultConfig, MinConnectTimeout: ConnectTimeout}),
		grpc.WithDefaultCallOptions(grpc.MaxCallRecvMsgSize(MaxRecvBytes)))
	if err != nil {
		return err
	}
	defer conn.Close()

	sctx, cancel := context.WithCancel(ctx)
	defer cancel()
	// No Welcome in time (connect, TLS and the healer's answer): the session
	// ends and the link reconnects.
	deadline := time.AfterFunc(WelcomeTimeout, cancel)
	stream, err := healsv1.NewProbeLinkClient(conn).Connect(sctx)
	if err != nil {
		return err
	}

	nonce := make([]byte, 16)
	if _, err := crand.Read(nonce); err != nil {
		return err
	}
	hello := &healsv1.Hello{Patient: l.cfg.Patient, ProbeKind: l.cfg.ProbeKind, ProbeVersion: l.cfg.ProbeVersion, ProtocolVersion: ProtocolVersion, Remedies: l.cfg.Remedies, ProbeNonce: nonce}
	if err := stream.Send(&healsv1.ProbeMessage{Body: &healsv1.ProbeMessage_Hello{Hello: hello}}); err != nil {
		return err
	}

	first, err := stream.Recv()
	if !deadline.Stop() && err == nil {
		err = fmt.Errorf("no Welcome within %s", WelcomeTimeout)
	}
	if err != nil {
		return err
	}
	if err := l.refused(first); err != nil {
		return err
	}
	w := first.GetWelcome()
	if w == nil {
		return fmt.Errorf("expected Welcome, got %T", first.GetBody())
	}
	session := w.GetSessionId()
	if !OwnSession(session, nonce) {
		return fmt.Errorf("welcome session %s is not for this connection", LogString(session))
	}
	l.setStatus("ready", session)
	l.mu.Lock()
	l.acks = acknowledges(w.GetProtocolVersion())
	l.keepResults = atLeast(w.GetProtocolVersion(), 1, 4)
	if !l.keepResults {
		l.unacked = nil
	}
	l.mu.Unlock()
	// From here every send is bounded: one that stalls cancels the session.
	out := bounded{stream, cancel, l.cfg.SendTimeout}
	// Results kept from earlier sessions first, then the pending batches.
	if err := l.sendUnacked(out, session); err != nil {
		return err
	}
	if err := l.resendPending(out); err != nil {
		return err
	}

	maxBatch := int(w.GetMaxBatchSize())
	if maxBatch <= 0 {
		maxBatch = 500
	}
	hb := time.Duration(max(w.GetHeartbeatSeconds(), 1)) * time.Second

	recvErr := make(chan error, 1)
	// Treatment results go out through the main loop: a gRPC stream must not
	// be written from two goroutines. Kept results (1.4) go from the link's
	// store when resultsReady wakes it, the others through results.
	results := make(chan *healsv1.TreatmentResult, 8)
	go func() {
		refused := refusedSteps{}
		window, n := time.Now(), 0
		for {
			m, err := stream.Recv()
			if err != nil {
				recvErr <- err
				return
			}
			if now := time.Now(); now.Sub(window) >= time.Minute {
				window, n = now, 0
			}
			if n++; n > MaxInboundPerMinute {
				recvErr <- errTooManyMessages
				return
			}
			if a := m.GetBatchAck(); a != nil {
				l.ack(a)
			}
			if a := m.GetResultAck(); a != nil {
				l.resultAck(a)
			}
			if req := m.GetTreatment(); req != nil {
				if err := l.dispatch(sctx, session, refused, req.GetEnvelope(), results); err != nil {
					recvErr <- err
					return
				}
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
		case res := <-results:
			msg := &healsv1.ProbeMessage{Body: &healsv1.ProbeMessage_TreatmentResult{TreatmentResult: res}}
			if err := out.Send(msg); err != nil {
				return err
			}
		case <-l.resultsReady:
			if err := l.sendUnacked(out, session); err != nil {
				return err
			}
		case <-beat.C:
			msg := &healsv1.ProbeMessage{Body: &healsv1.ProbeMessage_Heartbeat{Heartbeat: &healsv1.Heartbeat{At: timestamppb.Now()}}}
			if err := out.Send(msg); err != nil {
				return err
			}
			if err := l.resendRetries(out); err != nil {
				return err
			}
		case <-flush.C:
			if err := l.flush(out, maxBatch); err != nil {
				return err
			}
		}
	}
}

// linkStream is the probe's side of a link session.
type linkStream = grpc.BidiStreamingClient[healsv1.ProbeMessage, healsv1.HealerMessage]

var errSendTimeout = errors.New("send to healer timed out")

// bounded sends on a session's stream, each within timeout. A send that
// doesn't complete in time (the healer stopped reading, or withholds HTTP/2
// flow-control window) cancels the session, which unblocks it: the session
// ends like a lost connection, never wedged.
type bounded struct {
	linkStream
	cancel  context.CancelFunc
	timeout time.Duration
}

func (b bounded) Send(m *healsv1.ProbeMessage) error {
	t := time.AfterFunc(b.timeout, b.cancel)
	err := b.linkStream.Send(m)
	if !t.Stop() {
		return errSendTimeout
	}
	return err
}

func (l *Link) flush(stream linkStream, maxBatch int) error {
	for {
		batch, dropped := l.take(maxBatch)
		if len(batch) == 0 && dropped == 0 {
			return nil
		}
		sb := &healsv1.SignalBatch{Signals: batch, Dropped: dropped}
		acks := l.keep(sb)
		msg := &healsv1.ProbeMessage{Body: &healsv1.ProbeMessage_Signals{Signals: sb}}
		if err := stream.Send(msg); err != nil {
			if !acks {
				l.putBack(batch, dropped)
			}
			return err
		}
		l.mu.Lock()
		l.sent += uint64(len(batch))
		l.mu.Unlock()
	}
}

// take removes the next batch from the buffer: at most n signals and
// MaxBatchBytes encoded. A signal over MaxSignalBytes is dropped and counted.
func (l *Link) take(n int) ([]*healsv1.Signal, uint64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	var batch []*healsv1.Signal
	size, i := 0, 0
	for ; i < len(l.buf) && len(batch) < n; i++ {
		sz := proto.Size(l.buf[i])
		if sz > MaxSignalBytes {
			l.bufBytes -= sz
			l.dropped++
			continue
		}
		if len(batch) > 0 && size+sz > MaxBatchBytes {
			break
		}
		batch = append(batch, l.buf[i])
		size += sz
		l.bufBytes -= sz
	}
	l.buf = l.buf[i:]
	dropped := l.dropped
	l.dropped = 0
	return batch, dropped
}

// OwnSession reports whether a Welcome's session id belongs to the
// connection whose Hello carried nonce: it starts with the nonce's lowercase
// hex and a ".". A step signed for any other session is never admitted here.
func OwnSession(session string, nonce []byte) bool {
	return len(nonce) == 16 && strings.HasPrefix(session, hex.EncodeToString(nonce)+".")
}

// PlaintextTarget is the address to dial for a plaintext healer: a loopback
// IP as given, or the loopback address a name resolves to (every address it
// resolves to must be loopback). Anything else needs TLS.
func PlaintextTarget(ctx context.Context, addr string, lookup func(context.Context, string) ([]netip.Addr, error)) (string, error) {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return "", fmt.Errorf("plaintext healer %q: %w", addr, err)
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		if !ip.IsLoopback() {
			return "", fmt.Errorf("plaintext only to a loopback healer, not %q; set TLS", addr)
		}
		return addr, nil
	}
	if lookup == nil {
		lookup = func(ctx context.Context, h string) ([]netip.Addr, error) {
			return net.DefaultResolver.LookupNetIP(ctx, "ip", h)
		}
	}
	ips, err := lookup(ctx, host)
	if err != nil || len(ips) == 0 {
		return "", fmt.Errorf("plaintext healer %q: no address: %v", addr, err)
	}
	for _, ip := range ips {
		if !ip.Unmap().IsLoopback() {
			return "", fmt.Errorf("plaintext only to a loopback healer: %q resolves to %s; set TLS", host, ip)
		}
	}
	return net.JoinHostPort(ips[0].Unmap().String(), port), nil
}

// putBack returns an unsent batch to the front of the buffer.
func (l *Link) putBack(batch []*healsv1.Signal, dropped uint64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.buf = append(batch, l.buf...)
	for _, s := range batch {
		l.bufBytes += proto.Size(s)
	}
	l.dropped += dropped
	l.trim()
}

var (
	errTooManyMessages = fmt.Errorf("the healer sent more than %d messages in a minute", MaxInboundPerMinute)
	errTooManyRefused  = fmt.Errorf("more than %d treatment steps refused in this session", MaxRefused)
)

// refusedSteps are the digests of the envelopes a session refused without
// checking them (MaxTreatments). Only the session's receiving goroutine
// uses it.
type refusedSteps map[[sha256.Size]byte]struct{}

// dispatch runs a treatment step when a slot is free. Otherwise it answers
// REJECTED (rate_limited) inline, without a goroutine, and remembers the
// envelope in refused: sent again in the session it is answered as a replay.
// If the results queue is full an answer is dropped (the healer times the
// step out). Results are handed over only while the session lives, so
// nothing blocks after it ends; with a healer that acknowledges results they
// are kept instead (deliver). The error ends the session: more than
// MaxRefused envelopes refused in it.
func (l *Link) dispatch(sctx context.Context, session string, refused refusedSteps, env *healsv1.SignedEnvelope, results chan<- *healsv1.TreatmentResult) error {
	digest := sha256.Sum256(env.GetPayload())
	if _, again := refused[digest]; again {
		l.cfg.Log.Debug("treatment refused: refused before in this session", "patient", l.cfg.Patient)
		l.deliver(sctx, session, refuseStep(env, healsv1.RejectReason_REJECT_REASON_REPLAY), results, false)
		return nil
	}
	select {
	case l.slots <- struct{}{}:
	default:
		l.cfg.Log.Debug("treatment refused: too many in flight", "patient", l.cfg.Patient, "max", MaxTreatments)
		refused[digest] = struct{}{}
		l.deliver(sctx, session, refuseStep(env, healsv1.RejectReason_REJECT_REASON_RATE_LIMITED), results, false)
		if len(refused) > MaxRefused {
			return errTooManyRefused
		}
		return nil
	}
	go func() {
		defer func() { <-l.slots }()
		r := l.treat(sctx, session, env)
		if r == nil {
			return
		}
		l.deliver(sctx, session, r, results, true)
	}()
	return nil
}

// deliver labels a result with the session its step arrived on and hands it
// to that session's main loop. With a healer that acknowledges results it is
// kept (keepResult), and sent from there, even when its session has ended.
// Otherwise it goes through results while the session lives: a step's
// result (wait) waits for the main loop, a refusal is dropped when the
// queue is full (answer).
func (l *Link) deliver(sctx context.Context, session string, r *healsv1.TreatmentResult, results chan<- *healsv1.TreatmentResult, wait bool) {
	r.SessionId = session
	if l.keepResult(r) {
		return
	}
	if !wait {
		answer(results, r)
		return
	}
	select {
	case results <- r:
	case <-sctx.Done():
	}
}

// answer hands a refusal to the session without waiting: if the results
// queue is full it is dropped.
func answer(results chan<- *healsv1.TreatmentResult, r *healsv1.TreatmentResult) {
	select {
	case results <- r:
	default:
	}
}

// refuseStep answers a step the link refuses without running it. The ids come
// from the unverified payload, as for any rejection: they only label the
// answer.
func refuseStep(env *healsv1.SignedEnvelope, reason healsv1.RejectReason) *healsv1.TreatmentResult {
	step := &healsv1.TreatmentStep{}
	_ = proto.Unmarshal(env.GetPayload(), step)
	return &healsv1.TreatmentResult{
		TreatmentId: step.GetTreatmentId(), StepIndex: step.GetStepIndex(),
		Outcome: healsv1.Outcome_OUTCOME_REJECTED, RejectReason: reason,
	}
}

// running reports the treatment steps in flight.
func (l *Link) running() int { return len(l.slots) }

func (l *Link) treat(ctx context.Context, session string, env *healsv1.SignedEnvelope) *healsv1.TreatmentResult {
	if l.cfg.Treat != nil {
		return l.cfg.Treat(ctx, l.cfg.Patient, session, env)
	}
	return &healsv1.TreatmentResult{Outcome: healsv1.Outcome_OUTCOME_REJECTED, RejectReason: healsv1.RejectReason_REJECT_REASON_UNKNOWN_REMEDY}
}

// acknowledges: a healer that announces a compatible version in Welcome
// acknowledges batches (1.2+; 1.1 healers leave it empty).
func acknowledges(version string) bool {
	major, _, _ := strings.Cut(ProtocolVersion, ".")
	return version != "" && strings.HasPrefix(version, major+".")
}

// atLeast reports whether a Welcome's protocol version is major.minor or
// later, compared as numbers; an empty or malformed one is not (a 1.1 healer
// leaves it empty).
func atLeast(version string, major, minor int) bool {
	a, b, ok := strings.Cut(version, ".")
	if !ok {
		return false
	}
	b, _, _ = strings.Cut(b, ".") // a patch number, if any, doesn't count
	ma, err1 := strconv.Atoi(a)
	mi, err2 := strconv.Atoi(b)
	if err1 != nil || err2 != nil {
		return false
	}
	return ma > major || ma == major && mi >= minor
}

// unackedResult is a treatment result kept until the healer acknowledges
// it: when it was kept, and the session it was last sent on ("" if none).
type unackedResult struct {
	res    *healsv1.TreatmentResult
	at     time.Time
	sentOn string
}

// keepResult keeps a result until its ResultAck, when the last healer
// welcomed acknowledges results, and wakes the session's main loop to send
// it; false (nothing kept) otherwise. Past MaxUnackedResults one is given
// up: the oldest refusal, else the oldest result, so refusals (a step past
// MaxTreatments is refused unchecked) can't push out a step that ran.
func (l *Link) keepResult(r *healsv1.TreatmentResult) bool {
	l.mu.Lock()
	if !l.keepResults {
		l.mu.Unlock()
		return false
	}
	now := l.now()
	l.expireResults(now)
	l.unacked = append(l.unacked, &unackedResult{res: r, at: now})
	for len(l.unacked) > MaxUnackedResults {
		i := 0
		for j, k := range l.unacked {
			if k.res.GetOutcome() == healsv1.Outcome_OUTCOME_REJECTED {
				i = j
				break
			}
		}
		l.giveUpResult(i, "treatment result given up: too many unacknowledged")
	}
	l.mu.Unlock()
	select {
	case l.resultsReady <- struct{}{}:
	default:
	}
	return true
}

// expireResults gives up the kept results older than MaxUnackedResultAge.
// Callers hold mu.
func (l *Link) expireResults(now time.Time) {
	for len(l.unacked) > 0 && now.Sub(l.unacked[0].at) > MaxUnackedResultAge {
		l.giveUpResult(0, "treatment result given up: unacknowledged for too long")
	}
}

// giveUpResult forgets the i-th kept result. Callers hold mu.
func (l *Link) giveUpResult(i int, why string) {
	r := l.unacked[i].res
	l.unacked = append(l.unacked[:i:i], l.unacked[i+1:]...)
	l.cfg.Log.Warn(why, "patient", l.cfg.Patient, "treatment", LogString(r.GetTreatmentId()), "step", r.GetStepIndex(), "outcome", r.GetOutcome())
}

// resultAck forgets the oldest kept result for the ack's treatment and step.
func (l *Link) resultAck(a *healsv1.ResultAck) {
	l.mu.Lock()
	defer l.mu.Unlock()
	for i, k := range l.unacked {
		if k.res.GetTreatmentId() == a.GetTreatmentId() && k.res.GetStepIndex() == a.GetStepIndex() {
			l.unacked = append(l.unacked[:i:i], l.unacked[i+1:]...)
			return
		}
	}
}

// sendUnacked sends, oldest first, every kept result not yet sent on this
// session: after Welcome those kept from earlier sessions, later each result
// just kept. A result goes unchanged, still naming the session its step
// arrived on. One whose send fails stays kept for the next session.
func (l *Link) sendUnacked(stream linkStream, session string) error {
	l.mu.Lock()
	l.expireResults(l.now())
	var due []*unackedResult
	for _, k := range l.unacked {
		if k.sentOn != session {
			due = append(due, k)
		}
	}
	l.mu.Unlock()
	for _, k := range due {
		msg := &healsv1.ProbeMessage{Body: &healsv1.ProbeMessage_TreatmentResult{TreatmentResult: k.res}}
		if err := stream.Send(msg); err != nil {
			return err
		}
		l.mu.Lock()
		k.sentOn = session
		l.mu.Unlock()
	}
	return nil
}

// keep gives the batch an id and holds it until acknowledged, when the
// healer acknowledges. Past MaxPending the oldest is given up; its signals
// are reported as dropped in a later batch.
func (l *Link) keep(b *healsv1.SignalBatch) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	// A batch that only reports dropped signals is sent once, without an id,
	// and not kept: keeping it would push out the next oldest batch, whose
	// drop would make another such batch, and so on without end.
	if !l.acks || len(b.GetSignals()) == 0 {
		return false
	}
	b.BatchId = l.nextBatch
	l.nextBatch++
	l.pending[b.BatchId] = b
	l.sizes[b.BatchId] = proto.Size(b)
	l.pendBytes += l.sizes[b.BatchId]
	l.attempts[b.BatchId] = 1
	// The newest batch is always kept: it is about to be sent.
	for len(l.pending) > l.cfg.MaxPending || (l.pendBytes > l.cfg.MaxPendingBytes && len(l.pending) > 1) {
		l.giveUp(l.pendingIDs()[0], "no ack for batch; signals dropped")
	}
	return true
}

// giveUp forgets a pending batch and counts its signals as dropped. Callers
// hold mu.
func (l *Link) giveUp(id uint64, why string) {
	gone := l.pending[id]
	l.forget(id)
	l.dropped += uint64(len(gone.GetSignals())) + gone.GetDropped()
	l.cfg.Log.Warn(why, "patient", l.cfg.Patient, "batch", id, "signals", len(gone.GetSignals()))
}

// again counts one more send of a pending batch, or gives it up once it was
// sent MaxBatchAttempts times. Callers hold mu.
func (l *Link) again(id uint64) bool {
	if l.attempts[id] >= MaxBatchAttempts {
		l.giveUp(id, "batch sent too often without an ack; signals dropped")
		return false
	}
	l.attempts[id]++
	return true
}

func (l *Link) ack(a *healsv1.BatchAck) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if _, ok := l.pending[a.GetBatchId()]; !ok {
		return
	}
	if a.GetRetry() {
		l.resend[a.GetBatchId()] = true
		return
	}
	l.forget(a.GetBatchId())
}

// forget removes a pending batch. Callers hold mu.
func (l *Link) forget(id uint64) {
	l.pendBytes -= l.sizes[id]
	delete(l.pending, id)
	delete(l.sizes, id)
	delete(l.resend, id)
	delete(l.attempts, id)
}

// pendingIDs, oldest first. Callers hold mu.
func (l *Link) pendingIDs() []uint64 {
	ids := make([]uint64, 0, len(l.pending))
	for id := range l.pending {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	return ids
}

// resendPending sends every pending batch again after Welcome. A healer that
// no longer acknowledges gets them once, without ids.
func (l *Link) resendPending(stream linkStream) error {
	l.mu.Lock()
	var batches []*healsv1.SignalBatch
	for _, id := range l.pendingIDs() {
		if l.acks && !l.again(id) {
			continue
		}
		b := l.pending[id]
		if !l.acks {
			b = &healsv1.SignalBatch{Signals: b.GetSignals(), Dropped: b.GetDropped()}
		}
		batches = append(batches, b)
	}
	if !l.acks {
		l.pending = map[uint64]*healsv1.SignalBatch{}
		l.sizes = map[uint64]int{}
		l.pendBytes = 0
		l.attempts = map[uint64]int{}
	}
	l.resend = map[uint64]bool{}
	l.mu.Unlock()
	return send(stream, batches)
}

func (l *Link) resendRetries(stream linkStream) error {
	l.mu.Lock()
	var batches []*healsv1.SignalBatch
	for _, id := range l.pendingIDs() {
		if l.resend[id] && l.again(id) {
			batches = append(batches, l.pending[id])
		}
	}
	l.resend = map[uint64]bool{}
	l.mu.Unlock()
	return send(stream, batches)
}

func send(stream linkStream, batches []*healsv1.SignalBatch) error {
	for _, b := range batches {
		if err := stream.Send(&healsv1.ProbeMessage{Body: &healsv1.ProbeMessage_Signals{Signals: b}}); err != nil {
			return err
		}
	}
	return nil
}

// refused is the error for a Refusal answering Hello, nil for anything
// else. It logs the first refusal and every 100th: the link retries for
// good, and the healer's strings are not to fill the log.
func (l *Link) refused(m *healsv1.HealerMessage) error {
	r := m.GetRefusal()
	if r == nil {
		return nil
	}
	l.mu.Lock()
	l.refusals++
	n := l.refusals
	l.mu.Unlock()
	if n == 1 || n%100 == 0 {
		l.cfg.Log.Warn("healer refused this probe", "patient", l.cfg.Patient, "reason", LogString(r.GetReason()), "detail", LogString(r.GetDetail()), "refusals", n)
	}
	return &refusal{reason: r.GetReason(), detail: r.GetDetail()}
}

func (l *Link) setStatus(status, session string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.status, l.sessionID = status, session
}

// MaxLogString is how many bytes of a peer's string LogString keeps.
const MaxLogString = 200

// LogString makes a string from the healer (or any peer) safe for a log
// line: cut to MaxLogString bytes on a rune boundary, marked "..." when cut,
// and quoted with strconv.Quote, so CR, LF and other control bytes can't
// forge a line and the length is bounded.
func LogString(s string) string {
	if len(s) > MaxLogString {
		n := MaxLogString
		for n > 0 && !utf8.RuneStart(s[n]) {
			n--
		}
		s = s[:n] + "..."
	}
	return strconv.Quote(s)
}

// LogError is LogString of an error's text; nil stays nil.
func LogError(err error) any {
	if err == nil {
		return nil
	}
	return LogString(err.Error())
}
