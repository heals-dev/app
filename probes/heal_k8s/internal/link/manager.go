package link

import (
	"context"
	"sync"

	"github.com/interposed/afaik/probes/heal_k8s/internal/detect"
	"github.com/interposed/afaik/probes/heal_k8s/internal/signal"
)

// Manager keeps one link per patient, started on the patient's first symptom.
// The protocol gives each probe stream exactly one patient, and the healer
// drops signals for any other patient on that stream.
type Manager struct {
	ctx  context.Context
	base Config

	mu    sync.Mutex
	links map[string]*Link
}

// NewManager returns a manager whose links run until ctx is done.
func NewManager(ctx context.Context, base Config) *Manager {
	return &Manager{ctx: ctx, base: base, links: map[string]*Link{}}
}

// Emit sends a symptom to its patient's link.
func (m *Manager) Emit(s detect.Symptom) {
	sig, err := signal.ToWire(s)
	if err != nil {
		m.base.logger().Warn("dropping symptom", "symptom", s.String(), "err", err)
		return
	}
	m.link(s.Patient).Enqueue(sig)
}

// Links returns each patient's link stats.
func (m *Manager) Links() map[string]Stats {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make(map[string]Stats, len(m.links))
	for p, l := range m.links {
		out[p] = l.Stats()
	}
	return out
}

func (m *Manager) link(patient string) *Link {
	m.mu.Lock()
	defer m.mu.Unlock()
	if l, ok := m.links[patient]; ok {
		return l
	}
	cfg := m.base
	cfg.Patient = patient
	l := New(cfg)
	m.links[patient] = l
	go l.Run(m.ctx)
	return l
}

func (c Config) logger() interface {
	Warn(string, ...any)
} {
	if c.Log != nil {
		return c.Log
	}
	return New(c).cfg.Log
}
