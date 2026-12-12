package watch

import (
	"context"
	"log/slog"
	"sync"
	"sync/atomic"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/kubernetes"
)

// DefaultPodsPerShare and DefaultDeploymentsPerShare are how many pods and
// deployments each share of their cache holds by default (Cap).
const (
	DefaultPodsPerShare        = 1000
	DefaultDeploymentsPerShare = 100
)

// ListPage is how many objects a list asks the API server for at a time.
// Each page is capped and slimmed before the next is fetched, so a list
// never holds more than one page of whole objects, however many the
// namespace has.
const ListPage = 10

// Cap bounds how many objects of a kind (pods, deployments) the informers
// cache. Each configured (patient, namespace) pair is a share, and so is
// each watched namespace's objects of patients it doesn't allow
// (unconfigured names): a share holds at most perShare objects, and all
// shares together at most perShare times their number, so a share that is
// full never takes room from another. An object past its share is refused,
// not cached: its events are dropped before the informer sees them, so it
// costs nothing and no symptom of it is reported. It is counted (Refused),
// and the first refusal of each share is logged. An object with no patient
// label (on itself, or on a deployment's pod template) is never cached: no
// symptom is reported for it anyway. An object already cached keeps its
// place (charged to the share it was admitted to, whatever its labels
// become) until it is deleted; room it leaves goes to the next object of
// that share that the API lists or changes. A relist admits the objects
// cached before first, then the others in the API's order.
type Cap struct {
	kind       string // for the log
	per, total int
	allow      func(patient, namespace string) bool
	log        *slog.Logger

	mu     sync.Mutex
	objs   map[objKey]share           // admitted objects, and the share each is charged to
	counts map[share]int              // admitted objects per share
	prev   map[string]map[objKey]bool // a namespace's objects before its relist
	logged map[share]bool

	// Refused counts events dropped over a share.
	Refused atomic.Int64
}

type objKey struct{ ns, name string }

// share is a (patient, namespace) pair; patient "" is the namespace's
// objects of patients it doesn't allow.
type share struct{ patient, ns string }

// NewPodCap returns a cap of perShare pods for each of shares shares (Shares).
func NewPodCap(perShare, shares int, allow func(patient, namespace string) bool, log *slog.Logger) *Cap {
	return newCap("pod", perShare, shares, allow, log)
}

// NewDeploymentCap returns a cap of perShare deployments for each of shares
// shares (Shares).
func NewDeploymentCap(perShare, shares int, allow func(patient, namespace string) bool, log *slog.Logger) *Cap {
	return newCap("deployment", perShare, shares, allow, log)
}

func newCap(kind string, perShare, shares int, allow func(patient, namespace string) bool, log *slog.Logger) *Cap {
	if log == nil {
		log = slog.Default()
	}
	return &Cap{kind: kind, per: perShare, total: perShare * shares, allow: allow, log: log,
		objs: map[objKey]share{}, counts: map[share]int{}, prev: map[string]map[objKey]bool{}, logged: map[share]bool{}}
}

// Shares is the number of cache shares for these watched namespaces:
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

// patientOf is the patient an object names, as detect reads it: its own
// label, or for a deployment its pod template's.
func patientOf(o metav1.Object) (string, bool) {
	if patient, ok := detect.Patient(o.GetLabels()); ok {
		return patient, true
	}
	if d, ok := o.(*appsv1.Deployment); ok {
		return detect.Patient(d.Spec.Template.Labels)
	}
	return "", false
}

// admit reports whether o is, or now gets, a place. Called with c.mu held.
func (c *Cap) admit(o metav1.Object) bool {
	k := objKey{o.GetNamespace(), o.GetName()}
	if _, ok := c.objs[k]; ok {
		return true
	}
	patient, ok := patientOf(o)
	if !ok {
		return false
	}
	s := share{patient, o.GetNamespace()}
	if !c.allow(patient, s.ns) {
		s.patient = ""
	}
	if c.counts[s] >= c.per || len(c.objs) >= c.total {
		c.Refused.Add(1)
		if !c.logged[s] {
			c.logged[s] = true
			c.log.Warn(c.kind+" cache share full: further "+c.kind+"s of it are not watched until one is deleted",
				"patient", s.patient, "namespace", s.ns, c.kind+"s", c.per)
		}
		return false
	}
	c.objs[k] = s
	c.counts[s]++
	return true
}

// forget frees k's place. Called with c.mu held.
func (c *Cap) forget(k objKey) bool {
	s, ok := c.objs[k]
	if !ok {
		return false
	}
	delete(c.objs, k)
	if c.counts[s]--; c.counts[s] == 0 {
		delete(c.counts, s)
	}
	return true
}

// list reports which objects of a page of ns's list have a place. The first
// page of a list starts the namespace over: the informer replaces what it
// holds with the list.
func (c *Cap) list(ns string, first bool, page []metav1.Object) []bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if first {
		prev := map[objKey]bool{}
		for k := range c.objs {
			if k.ns == ns {
				prev[k] = c.forget(k)
			}
		}
		c.prev[ns] = prev
	}
	keep := make([]bool, len(page))
	for pass := range 2 {
		for i, o := range page {
			if c.prev[ns][objKey{o.GetNamespace(), o.GetName()}] == (pass == 0) {
				keep[i] = c.admit(o)
			}
		}
	}
	return keep
}

// event passes a watch event on only for an object with a place.
func (c *Cap) event(e watch.Event) (watch.Event, bool) {
	o, ok := e.Object.(metav1.Object)
	if !ok {
		return e, true
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	switch e.Type {
	case watch.Added, watch.Modified:
		return e, c.admit(o)
	case watch.Deleted:
		return e, c.forget(objKey{o.GetNamespace(), o.GetName()})
	}
	return e, true
}

// capListWatch lists and watches ns's objects of one kind through c. A list
// is paged (ListPage objects at a time, read from etcd rather than a whole
// list from the watch cache), and each page is capped and slimmed before
// the next is fetched. It declines watch-list streaming, so every list goes
// through List and c sees where a relist starts.
type capListWatch struct {
	ns       string
	c        *Cap
	selector string
	list     func(context.Context, metav1.ListOptions) (runtime.Object, error)
	watch    func(context.Context, metav1.ListOptions) (watch.Interface, error)
	slim     func(any) (any, error)
	empty    func() runtime.Object
}

// podListWatch is ns's pods that carry the patient label; slim is what
// each pod kept is cut to.
func podListWatch(cs kubernetes.Interface, ns string, c *Cap, slim func(any) (any, error)) capListWatch {
	pods := cs.CoreV1().Pods(ns)
	return capListWatch{ns: ns, c: c, selector: detect.PatientLabel, slim: slim,
		list:  func(ctx context.Context, o metav1.ListOptions) (runtime.Object, error) { return pods.List(ctx, o) },
		watch: pods.Watch, empty: func() runtime.Object { return &corev1.PodList{} }}
}

// deploymentListWatch is ns's deployments. They may carry the patient label
// on their pod template only, so the API can't filter them: c drops those
// with none.
func deploymentListWatch(cs kubernetes.Interface, ns string, c *Cap) capListWatch {
	deps := cs.AppsV1().Deployments(ns)
	return capListWatch{ns: ns, c: c, slim: slimDeployment,
		list:  func(ctx context.Context, o metav1.ListOptions) (runtime.Object, error) { return deps.List(ctx, o) },
		watch: deps.Watch, empty: func() runtime.Object { return &appsv1.DeploymentList{} }}
}

func (lw capListWatch) ListWithContext(ctx context.Context, o metav1.ListOptions) (runtime.Object, error) {
	// Never the whole list at once: resourceVersion "0" (or a match) would
	// be served from the watch cache, which ignores the limit.
	o.LabelSelector, o.ResourceVersion, o.ResourceVersionMatch, o.Limit, o.Continue = lw.selector, "", "", ListPage, ""
	var kept []runtime.Object
	var rv string
	for first := true; ; first = false {
		page, err := lw.list(ctx, o)
		if err != nil {
			return nil, err
		}
		objs, err := meta.ExtractList(page)
		if err != nil {
			return nil, err
		}
		metas := make([]metav1.Object, len(objs))
		for i, obj := range objs {
			if metas[i], err = meta.Accessor(obj); err != nil {
				return nil, err
			}
		}
		for i, keep := range lw.c.list(lw.ns, first, metas) {
			if !keep {
				continue
			}
			// A slim copy: nothing kept refers to the page.
			s, err := lw.slim(objs[i])
			if err != nil {
				return nil, err
			}
			kept = append(kept, s.(runtime.Object))
		}
		m, err := meta.ListAccessor(page)
		if err != nil {
			return nil, err
		}
		rv, o.Continue = m.GetResourceVersion(), m.GetContinue()
		if o.Continue == "" {
			break
		}
	}
	out := lw.empty()
	if err := meta.SetList(out, kept); err != nil {
		return nil, err
	}
	m, _ := meta.ListAccessor(out)
	m.SetResourceVersion(rv)
	return out, nil
}

func (lw capListWatch) WatchWithContext(ctx context.Context, o metav1.ListOptions) (watch.Interface, error) {
	o.LabelSelector = lw.selector
	w, err := lw.watch(ctx, o)
	if err != nil {
		return nil, err
	}
	return watch.Filter(w, lw.c.event), nil
}

func (lw capListWatch) List(o metav1.ListOptions) (runtime.Object, error) {
	return lw.ListWithContext(context.Background(), o)
}

func (lw capListWatch) Watch(o metav1.ListOptions) (watch.Interface, error) {
	return lw.WatchWithContext(context.Background(), o)
}

func (capListWatch) IsWatchListSemanticsUnSupported() bool { return true }
