package link

import (
	"context"
	"log/slog"
	"slices"
	"sort"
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

// Manager keeps one link per configured patient, started at once
// (StartAll) or on the patient's first symptom. The protocol gives each probe stream exactly one patient, and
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
	refused map[string]bool        // patients the healer refused for identity
	dropped map[string]uint64      // reason -> symptoms dropped
	warned  map[string]*nsWarnings // namespace -> the patients it was warned for
	logs    map[string]*logBucket
	budgets map[string]*logBucket // patient -> its signal budget
	rate    float64               // each patient's signals per second
	burst   float64               // and burst (signalShare)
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

// A dropped symptom is warned about once per (patient, namespace) within
// warnEvery. Each namespace gets its own share of at most
// maxWarnedPerNamespace patients, so one namespace inventing patient names
// can't use up the warnings of the others; past its share, the namespace
// gets one warning per warnEvery that names it, and the rest are counted.
const (
	maxWarnedPerNamespace = 16
	warnEvery             = 10 * time.Minute
)

type nsWarnings struct {
	patients map[string]time.Time // patient -> when it was warned
	capped   time.Time            // when the namespace's share was last reported full
}

// Each patient may send at most SignalBurst symptoms at once, then
// signalsPerSecond; the rest are dropped and counted (rate_limited). The
// healer takes the signals of all patients of this operator's certificate
// from one budget (healerSignalsPerSecond, burst healerSignalBurst), and
// refuses the excess: without a share of its own, one patient's pods could
// use it all up and the others' symptoms would be lost. With more than ten
// patients each share is cut to the healer's budget divided among them
// (signalShare), so all of them flooding at once still fit in it.
const (
	SignalBurst            = 100
	signalsPerSecond       = 20
	healerSignalsPerSecond = 200
	healerSignalBurst      = 1000
)

// signalShare is each of n patients' rate and burst: at most
// signalsPerSecond and SignalBurst, and together at most the healer's
// budget. The burst is never below one symptom.
func signalShare(n int) (rate, burst float64) {
	n = max(n, 1)
	rate = min(signalsPerSecond, float64(healerSignalsPerSecond)/float64(n))
	burst = max(1, min(SignalBurst, float64(healerSignalBurst)/float64(n)))
	return rate, burst
}

type logBucket struct {
	tokens     float64
	filled     time.Time
	suppressed uint64
}

// NewManager returns a manager whose links run until ctx is done. ps is the
// map of patients to their namespaces (--patients).
func NewManager(ctx context.Context, base Config, ps patients.Set) *Manager {
	rate, burst := signalShare(len(ps))
	return &Manager{
		ctx: ctx, base: base, patients: ps,
		links: map[string]*Link{}, refused: map[string]bool{},
		dropped: map[string]uint64{}, warned: map[string]*nsWarnings{},
		logs: map[string]*logBucket{}, budgets: map[string]*logBucket{},
		rate: rate, burst: burst, now: time.Now,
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
	if !m.withinBudget(s.Patient) {
		m.mu.Lock()
		m.dropped["rate_limited"]++
		m.mu.Unlock()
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

// withinBudget takes one symptom from the patient's signal budget. Only
// configured patients get one, so the map is bounded.
func (m *Manager) withinBudget(patient string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.now()
	b, ok := m.budgets[patient]
	if !ok {
		b = &logBucket{tokens: m.burst, filled: now}
		m.budgets[patient] = b
	}
	b.tokens = min(m.burst, b.tokens+now.Sub(b.filled).Seconds()*m.rate)
	b.filled = now
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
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
// (patient, namespace) within warnEvery, out of the namespace's own share, so
// a noisy or hostile namespace can't flood the log or silence the warnings
// about other namespaces.
func (m *Manager) drop(s detect.Symptom, reason string) {
	m.mu.Lock()
	m.dropped[reason]++
	first, capped := m.warn(s.Patient, s.Namespace)
	m.mu.Unlock()
	q := probelink.LogString
	switch {
	case first:
		logger(m.base).Warn("ignoring symptoms: patient not configured for this namespace",
			"patient", q(s.Patient), "namespace", q(s.Namespace), "reason", reason)
	case capped:
		logger(m.base).Warn("ignoring symptoms: too many unconfigured patients in this namespace; further ones are only counted",
			"namespace", q(s.Namespace), "patients_warned", maxWarnedPerNamespace, "reason", reason)
	}
}

// warn reports whether a dropped symptom of (patient, ns) is to be warned
// about (first), or whether the namespace's full share is (capped). m.mu held.
func (m *Manager) warn(patient, ns string) (first, capped bool) {
	now := m.now()
	w := m.warned[ns]
	if w == nil {
		if len(m.warned) >= maxLogBuckets {
			m.expireWarnings(now)
			if len(m.warned) >= maxLogBuckets {
				return false, false
			}
		}
		w = &nsWarnings{patients: map[string]time.Time{}}
		m.warned[ns] = w
	}
	for p, at := range w.patients {
		if now.Sub(at) >= warnEvery {
			delete(w.patients, p)
		}
	}
	if _, seen := w.patients[patient]; seen {
		return false, false
	}
	if len(w.patients) < maxWarnedPerNamespace {
		w.patients[patient] = now
		return true, false
	}
	if w.capped.IsZero() || now.Sub(w.capped) >= warnEvery {
		w.capped = now
		return false, true
	}
	return false, false
}

// expireWarnings forgets the namespaces with nothing warned within warnEvery.
func (m *Manager) expireWarnings(now time.Time) {
	for ns, w := range m.warned {
		live := now.Sub(w.capped) < warnEvery
		for _, at := range w.patients {
			live = live || now.Sub(at) < warnEvery
		}
		if !live {
			delete(m.warned, ns)
		}
	}
}

// StartAll starts the link of every configured patient the healer hasn't
// refused, so each patient's remedies are offered from the start: a
// treatment of a patient can be bound to this operator when the signal came
// from elsewhere (Falco, Hubble or Kyverno through HTTP ingest) and heal-k8s
// has seen no symptom of it. Each link is still one patient's, with its own
// buffer, budget and refusals. Only the patients with a namespace in
// watched are started: a heal-k8s run with --namespace offers remedies for
// the patients it watches, as its symptoms do.
func (m *Manager) StartAll(watched []string) {
	names := make([]string, 0, len(m.patients))
	for p, nss := range m.patients {
		for _, ns := range nss {
			if slices.Contains(watched, ns) {
				names = append(names, p)
				break
			}
		}
	}
	sort.Strings(names)
	for _, p := range names {
		m.link(p)
	}
}

// Dropped returns how many symptoms were dropped, by reason:
// unknown_patient, foreign_namespace, refused_by_healer, rate_limited.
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
