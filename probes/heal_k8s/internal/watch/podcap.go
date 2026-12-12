package watch

import (
	"context"
	"log/slog"
	"sync"
	"sync/atomic"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/kubernetes"
)

// DefaultPodsPerShare is how many pods each share of the pod cache holds by
// default (PodCap).
const DefaultPodsPerShare = 1000

// PodCap bounds how many pods the pod informers cache. Each configured
// (patient, namespace) pair is a share, and so is each watched namespace's
// pods of patients it doesn't allow (unconfigured names): a share holds at
// most perShare pods, and all shares together at most perShare times their
// number, so a share that is full never takes room from another. A pod past
// its share is refused, not cached: its events are dropped before the
// informer sees them, so it costs nothing and no symptom of it is reported.
// It is counted (Refused), and the first refusal of each share is logged.
// A pod already cached keeps its place (charged to the share it was admitted
// to, whatever its labels become) until it is deleted; room it leaves goes to
// the next pod of that share that the API lists or changes. A relist admits
// the pods cached before first, then the others in the API's order.
type PodCap struct {
	per, total int
	allow      func(patient, namespace string) bool
	log        *slog.Logger

	mu     sync.Mutex
	pods   map[podKey]podShare        // admitted pods, and the share each is charged to
	counts map[podShare]int           // admitted pods per share
	prev   map[string]map[podKey]bool // a namespace's pods before its relist
	logged map[podShare]bool

	// Refused counts pod events dropped over a share.
	Refused atomic.Int64
}

type podKey struct{ ns, name string }

// podShare is a (patient, namespace) pair; patient "" is the namespace's
// pods of patients it doesn't allow.
type podShare struct{ patient, ns string }

// NewPodCap returns a cap of perShare pods for each of shares shares (Shares).
func NewPodCap(perShare, shares int, allow func(patient, namespace string) bool, log *slog.Logger) *PodCap {
	if log == nil {
		log = slog.Default()
	}
	return &PodCap{per: perShare, total: perShare * shares, allow: allow, log: log,
		pods: map[podKey]podShare{}, counts: map[podShare]int{}, prev: map[string]map[podKey]bool{}, logged: map[podShare]bool{}}
}

// Shares is the number of pod cache shares for these watched namespaces:
// one per namespace, and one per (patient, namespace) pair allowed there.
func Shares(namespaces []string, patientNamespaces map[string][]string) int {
	n := len(namespaces)
	for _, nss := range patientNamespaces {
		for _, ns := range nss {
			for _, w := range namespaces {
				if w == ns {
					n++
				}
			}
		}
	}
	return n
}

func (c *PodCap) shareOf(p *corev1.Pod) podShare {
	if patient, ok := detect.Patient(p.Labels); ok && c.allow(patient, p.Namespace) {
		return podShare{patient, p.Namespace}
	}
	return podShare{"", p.Namespace}
}

// admit reports whether p is, or now gets, a place. Called with c.mu held.
func (c *PodCap) admit(p *corev1.Pod) bool {
	k := podKey{p.Namespace, p.Name}
	if _, ok := c.pods[k]; ok {
		return true
	}
	s := c.shareOf(p)
	if c.counts[s] >= c.per || len(c.pods) >= c.total {
		c.Refused.Add(1)
		if !c.logged[s] {
			c.logged[s] = true
			c.log.Warn("pod cache share full: further pods of it are not watched until one is deleted",
				"patient", s.patient, "namespace", s.ns, "pods", c.per)
		}
		return false
	}
	c.pods[k] = s
	c.counts[s]++
	return true
}

// forget frees k's place. Called with c.mu held.
func (c *PodCap) forget(k podKey) bool {
	s, ok := c.pods[k]
	if !ok {
		return false
	}
	delete(c.pods, k)
	if c.counts[s]--; c.counts[s] == 0 {
		delete(c.counts, s)
	}
	return true
}

// list keeps the pods of a page of ns's list that have a place. The first
// page of a list starts the namespace over: the informer replaces what it
// holds with the list.
func (c *PodCap) list(ns string, first bool, l *corev1.PodList) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if first {
		prev := map[podKey]bool{}
		for k := range c.pods {
			if k.ns == ns {
				prev[k] = c.forget(k)
			}
		}
		c.prev[ns] = prev
	}
	keep := make([]bool, len(l.Items))
	for pass := range 2 {
		for i := range l.Items {
			p := &l.Items[i]
			if c.prev[ns][podKey{p.Namespace, p.Name}] == (pass == 0) {
				keep[i] = c.admit(p)
			}
		}
	}
	items := l.Items[:0]
	for i, p := range l.Items {
		if keep[i] {
			items = append(items, p)
		}
	}
	l.Items = items
}

// event passes a watch event on only for a pod with a place.
func (c *PodCap) event(e watch.Event) (watch.Event, bool) {
	p, ok := e.Object.(*corev1.Pod)
	if !ok {
		return e, true
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	switch e.Type {
	case watch.Added, watch.Modified:
		return e, c.admit(p)
	case watch.Deleted:
		return e, c.forget(podKey{p.Namespace, p.Name})
	}
	return e, true
}

// podListWatch lists and watches ns's pods that carry the patient label,
// through c. It declines watch-list streaming, so every list goes through
// List and c sees where a relist starts.
type podListWatch struct {
	cs kubernetes.Interface
	ns string
	c  *PodCap
}

func (lw podListWatch) ListWithContext(ctx context.Context, o metav1.ListOptions) (runtime.Object, error) {
	o.LabelSelector = detect.PatientLabel
	l, err := lw.cs.CoreV1().Pods(lw.ns).List(ctx, o)
	if err != nil {
		return nil, err
	}
	lw.c.list(lw.ns, o.Continue == "", l)
	return l, nil
}

func (lw podListWatch) WatchWithContext(ctx context.Context, o metav1.ListOptions) (watch.Interface, error) {
	o.LabelSelector = detect.PatientLabel
	w, err := lw.cs.CoreV1().Pods(lw.ns).Watch(ctx, o)
	if err != nil {
		return nil, err
	}
	return watch.Filter(w, lw.c.event), nil
}

func (lw podListWatch) List(o metav1.ListOptions) (runtime.Object, error) {
	return lw.ListWithContext(context.Background(), o)
}

func (lw podListWatch) Watch(o metav1.ListOptions) (watch.Interface, error) {
	return lw.WatchWithContext(context.Background(), o)
}

func (podListWatch) IsWatchListSemanticsUnSupported() bool { return true }
