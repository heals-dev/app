package link

import (
	"context"
	"log/slog"
	"sync"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
	"github.com/heals-dev/app/probes/heal_k8s/internal/signal"
	"github.com/heals-dev/app/protocol/probelink"
)

// identityRefusals are the healer's refusals that retrying can't fix: this
// operator's certificate doesn't cover the patient. The link stops for good.
var identityRefusals = map[string]bool{"not_authorized": true, "missing_patient": true}

// Manager keeps one link per configured patient, started on the patient's
// first symptom. The protocol gives each probe stream exactly one patient, and
// the healer drops signals for any other patient on that stream.
//
// Only patients in the configured set get a link, and only symptoms from one
// of the patient's namespaces count: the heals.dev/patient label can be set by
// anyone who can create a pod in any watched namespace, so it is not proof of
// identity on its own. Everything else is dropped and counted.
type Manager struct {
	ctx      context.Context
	base     Config
	patients patients.Set

	mu      sync.Mutex
	links   map[string]*Link
	refused map[string]bool    // patients the healer refused for identity
	dropped map[string]uint64  // reason -> symptoms dropped
	warned  map[[2]string]bool // (patient, namespace) already logged
	logs    map[string]*logBucket
	now     func() time.Time
}

// Each namespace may log SymptomLogBurst admitted symptoms at once, then one
// every symptomLogEvery; the rest are counted and the count is logged with
// the namespace's next line. Only admitted symptoms are logged at all.
const (
	SymptomLogBurst = 10
	symptomLogEvery = 6 * time.Second
	maxLogBuckets   = 1024
)

type logBucket struct {
	tokens     float64
	filled     time.Time
	suppressed uint64
}

// NewManager returns a manager whose links run until ctx is done. ps is the
// map of patients to their namespaces (--patients).
func NewManager(ctx context.Context, base Config, ps patients.Set) *Manager {
	return &Manager{
		ctx: ctx, base: base, patients: ps,
		links: map[string]*Link{}, refused: map[string]bool{},
		dropped: map[string]uint64{}, warned: map[[2]string]bool{},
		logs: map[string]*logBucket{}, now: time.Now,
	}
}

// Emit sends a symptom to its patient's link, if the patient is configured,
// the symptom comes from one of its namespaces, and the healer hasn't refused
// the patient. A symptom is logged only once admitted, within its namespace's
// log limit, with every field quoted: the pod's creator writes most of them.
func (m *Manager) Emit(s detect.Symptom) {
	if reason := m.admit(s); reason != "" {
		m.drop(s, reason)
		return
	}
	m.logSymptom(s)
	sig, err := signal.ToWire(s)
	if err != nil {
		logger(m.base).Warn("dropping symptom", "symptom", probelink.LogString(s.String()), "err", probelink.LogError(err))
		return
	}
	if l := m.link(s.Patient); l != nil {
		l.Enqueue(sig)
	}
}

func (m *Manager) admit(s detect.Symptom) string {
	switch {
	case !m.patients.Known(s.Patient):
		return "unknown_patient"
	case !m.patients.Allows(s.Patient, s.Namespace):
		return "foreign_namespace"
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.refused[s.Patient] {
		return "refused_by_healer"
	}
	return ""
}

// logSymptom logs an admitted symptom, if its namespace's log limit allows.
func (m *Manager) logSymptom(s detect.Symptom) {
	m.mu.Lock()
	now := m.now()
	b, ok := m.logs[s.Namespace]
	if !ok {
		if len(m.logs) >= maxLogBuckets {
			m.mu.Unlock()
			return
		}
		b = &logBucket{tokens: SymptomLogBurst, filled: now}
		m.logs[s.Namespace] = b
	}
	b.tokens = min(SymptomLogBurst, b.tokens+float64(now.Sub(b.filled))/float64(symptomLogEvery))
	b.filled = now
	if b.tokens < 1 {
		b.suppressed++
		m.mu.Unlock()
		return
	}
	b.tokens--
	suppressed := b.suppressed
	b.suppressed = 0
	m.mu.Unlock()

	q := probelink.LogString
	logger(m.base).Info("symptom", "patient", q(s.Patient), "namespace", q(s.Namespace),
		"source", q(s.Source), "subject", q(s.Subject), "kind", q(s.Kind), "reason", q(s.Reason),
		"suppressed_before", suppressed)
}

// drop counts a symptom that doesn't count, and logs the first one of each
// (patient, namespace), so a noisy or hostile namespace can't flood the log.
func (m *Manager) drop(s detect.Symptom, reason string) {
	m.mu.Lock()
	m.dropped[reason]++
	key := [2]string{s.Patient, s.Namespace}
	first := !m.warned[key] && len(m.warned) < 1024
	if first {
		m.warned[key] = true
	}
	m.mu.Unlock()
	if first {
		logger(m.base).Warn("ignoring symptoms: patient not configured for this namespace",
			"patient", probelink.LogString(s.Patient), "namespace", probelink.LogString(s.Namespace), "reason", reason)
	}
}

// Dropped returns how many symptoms were dropped, by reason:
// unknown_patient, foreign_namespace, refused_by_healer.
func (m *Manager) Dropped() map[string]uint64 {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make(map[string]uint64, len(m.dropped))
	for k, v := range m.dropped {
		out[k] = v
	}
	return out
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

// link returns the patient's link, starting it on first use; nil when the
// healer has refused the patient.
func (m *Manager) link(patient string) *Link {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.refused[patient] {
		return nil
	}
	if l, ok := m.links[patient]; ok {
		return l
	}
	cfg := m.base
	cfg.Patient = patient
	cfg.OnRefused = func(reason, detail string) bool {
		if !identityRefusals[reason] {
			return false
		}
		m.mu.Lock()
		m.refused[patient] = true
		delete(m.links, patient)
		m.mu.Unlock()
		logger(m.base).Error("healer refused this operator for the patient: link stopped",
			"patient", patient, "reason", probelink.LogString(reason), "detail", probelink.LogString(detail))
		return true
	}
	l := New(cfg)
	m.links[patient] = l
	go l.Run(m.ctx)
	return l
}

func logger(c Config) *slog.Logger {
	if c.Log != nil {
		return c.Log
	}
	return slog.Default()
}
