// Package watch runs Kubernetes informers for pods and deployments and passes
// every symptom detect finds to emit, once detect.Quorum has decided what it
// counts for.
package watch

import (
	"context"
	"sync"
	"sync/atomic"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/informers"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/cache"
)

// Run watches until ctx is done. namespace "" means all namespaces. Pods are
// filtered server-side by the patient label; deployments may carry it on
// their pod template only, so they are filtered in detect.
//
// allow says whether a (patient, namespace) is configured. Anyone who can
// create a pod in a watched namespace can set the patient label, so a pod
// allow refuses gets no API lookups: its symptoms keep the pod's own name as
// their source and are dropped (and counted) by emit's receiver as before.
//
// lookups is the client owner lookups use (APIOwners): one of their own, so
// they never wait on the rate limiter of the client remedies use, however
// many owners pods name.
//
// patients is how many patients are configured: the global lookup budget is
// sized from it (LookupBudget).
func Run(ctx context.Context, cs, lookups kubernetes.Interface, namespace string, patients int,
	allow func(patient, namespace string) bool, emit func(detect.Symptom)) error {
	now := time.Now

	pods := informers.NewSharedInformerFactoryWithOptions(cs, 0,
		informers.WithNamespace(namespace),
		informers.WithTweakListOptions(func(o *metav1.ListOptions) { o.LabelSelector = detect.PatientLabel }),
	).Core().V1().Pods().Informer()

	deps := informers.NewSharedInformerFactoryWithOptions(cs, 0, informers.WithNamespace(namespace)).
		Apps().V1().Deployments().Informer()

	api := NewAPIOwners(ctx, lookups, patients)
	owners := func(p *corev1.Pod) detect.Owners {
		if patient, ok := detect.Patient(p.Labels); ok && allow(patient, p.Namespace) {
			return api.For(patient)
		}
		return nil
	}

	// A pod's symptom counts for its Deployment only once enough of the
	// Deployment's pods report it (detect.Quorum).
	quorum := detect.NewQuorum(detect.QuorumWindow)
	send := func(symptoms []detect.Symptom) {
		for _, s := range symptoms {
			emit(quorum.Count(s))
		}
	}

	if _, err := pods.AddEventHandler(cache.ResourceEventHandlerFuncs{
		AddFunc: func(obj any) {
			if p, ok := obj.(*corev1.Pod); ok {
				send(detect.PodSymptoms(nil, p, owners(p), now()))
			}
		},
		UpdateFunc: func(oldObj, newObj any) {
			o, ok1 := oldObj.(*corev1.Pod)
			n, ok2 := newObj.(*corev1.Pod)
			if ok1 && ok2 {
				send(detect.PodSymptoms(o, n, owners(n), now()))
			}
		},
	}); err != nil {
		return err
	}

	if _, err := deps.AddEventHandler(cache.ResourceEventHandlerFuncs{
		AddFunc: func(obj any) {
			if d, ok := obj.(*appsv1.Deployment); ok {
				send(detect.DeploymentSymptoms(nil, d, now()))
			}
		},
		UpdateFunc: func(oldObj, newObj any) {
			o, ok1 := oldObj.(*appsv1.Deployment)
			n, ok2 := newObj.(*appsv1.Deployment)
			if ok1 && ok2 {
				send(detect.DeploymentSymptoms(o, n, now()))
			}
		},
	}); err != nil {
		return err
	}

	go pods.Run(ctx.Done())
	go deps.Run(ctx.Done())
	cache.WaitForCacheSync(ctx.Done(), pods.HasSynced, deps.HasSynced)
	<-ctx.Done()
	return nil
}

// APIOwners reads a pod's controller chain from the API server (detect.Owners).
// It needs get on replicasets, deployments, statefulsets and daemonsets in the
// watched namespaces. A lookup that fails counts as "not there".
//
// Pods name their owners, so whoever creates pods chooses what is looked
// up. Each answer, found or not, is kept for ownerTTL: a pod that keeps
// flapping costs at most one lookup per owner per ownerTTL. Lookups have
// budgets too, token buckets: each patient's pods (For) one of
// PatientLookupsPerSecond with bursts of PatientLookupBurst, so one patient's
// pods can't use up the lookups of the others, and all of them together a
// global one (LookupBudget) that holds every configured patient's share at
// once, so patients that use up their own shares leave the others theirs.
// Past either a lookup is skipped and counts as "not there", so the symptom
// keeps the pod's own name as its source. At most ownerCacheSize answers are
// kept; past it the oldest goes.
type APIOwners struct {
	ctx    context.Context
	client kubernetes.Interface
	now    func() time.Time

	mu       sync.Mutex
	cache    map[ownerKey]ownerAnswer
	global   bucket
	perSec   float64 // the global budget's refill (LookupBudget)
	burst    float64 // and its bursts
	patients map[string]*bucket

	// Skipped counts lookups skipped over the budget.
	Skipped atomic.Int64
}

type ownerKey struct{ kind, ns, name string }

type ownerAnswer struct {
	obj any
	ok  bool
	at  time.Time
}

const (
	ownerLookup    = 5 * time.Second
	ownerTTL       = 10 * time.Second
	ownerCacheSize = 1024

	// OwnerLookupsPerSecond and OwnerLookupBurst are the least global
	// lookup budget (LookupBudget); the lookup client's own rate limit is
	// set to match (main).
	OwnerLookupsPerSecond = 2
	OwnerLookupBurst      = 20

	// PatientLookupsPerSecond and PatientLookupBurst are each patient's
	// share.
	PatientLookupsPerSecond = 1
	PatientLookupBurst      = 10
)

// LookupBudget is the global owner-lookup budget for patients configured
// patients: the sum of their shares, and at least OwnerLookupsPerSecond with
// bursts of OwnerLookupBurst. Every patient using its whole share at once
// still fits, so no patient's lookups are skipped because others' pods
// flooded theirs.
func LookupBudget(patients int) (perSecond float64, burst int) {
	return max(OwnerLookupsPerSecond, float64(patients*PatientLookupsPerSecond)),
		max(OwnerLookupBurst, patients*PatientLookupBurst)
}

// bucket is a token bucket.
type bucket struct {
	tokens float64
	filled time.Time // when tokens was last topped up
}

// refill tops b up for the time since it was last.
func (b *bucket) refill(now time.Time, perSecond, burst float64) {
	if !b.filled.IsZero() {
		b.tokens = min(burst, b.tokens+now.Sub(b.filled).Seconds()*perSecond)
	}
	b.filled = now
}

// NewAPIOwners returns owners that look up with client until ctx is done,
// with the global budget for patients configured patients (LookupBudget).
func NewAPIOwners(ctx context.Context, client kubernetes.Interface, patients int) *APIOwners {
	perSec, burst := LookupBudget(patients)
	return &APIOwners{ctx: ctx, client: client, now: time.Now, cache: map[ownerKey]ownerAnswer{},
		global: bucket{tokens: float64(burst)}, perSec: perSec, burst: float64(burst), patients: map[string]*bucket{}}
}

// take spends a token of the global budget and one of patient's, if both
// have one; "" spends from the global budget only. Called with o.mu held.
func (o *APIOwners) take(patient string) bool {
	now := o.now()
	o.global.refill(now, o.perSec, o.burst)
	var own *bucket
	if patient != "" {
		own = o.patients[patient]
		if own == nil {
			own = &bucket{tokens: PatientLookupBurst}
			o.patients[patient] = own
		}
		own.refill(now, PatientLookupsPerSecond, PatientLookupBurst)
		if own.tokens < 1 {
			return false
		}
	}
	if o.global.tokens < 1 {
		return false
	}
	o.global.tokens--
	if own != nil {
		own.tokens--
	}
	return true
}

// For returns the owners a pod of patient sees: lookups it causes are charged
// to patient's budget as well as the global one.
func (o *APIOwners) For(patient string) detect.Owners { return patientOwners{o, patient} }

type patientOwners struct {
	o       *APIOwners
	patient string
}

func (p patientOwners) ReplicaSet(ns, name string) (*appsv1.ReplicaSet, bool) {
	return p.o.replicaSet(p.patient, ns, name)
}

func (p patientOwners) Deployment(ns, name string) (*appsv1.Deployment, bool) {
	return p.o.deployment(p.patient, ns, name)
}

func (p patientOwners) StatefulSet(ns, name string) (*appsv1.StatefulSet, bool) {
	return p.o.statefulSet(p.patient, ns, name)
}

func (p patientOwners) DaemonSet(ns, name string) (*appsv1.DaemonSet, bool) {
	return p.o.daemonSet(p.patient, ns, name)
}

func lookup[T any](o *APIOwners, patient, kind, ns, name string, get func(context.Context) (*T, error)) (*T, bool) {
	key := ownerKey{kind, ns, name}
	o.mu.Lock()
	a, hit := o.cache[key]
	if hit && o.now().Sub(a.at) < ownerTTL {
		o.mu.Unlock()
		v, _ := a.obj.(*T)
		return v, a.ok
	}
	if !o.take(patient) {
		o.mu.Unlock()
		o.Skipped.Add(1)
		return nil, false
	}
	o.mu.Unlock()

	ctx, cancel := context.WithTimeout(o.ctx, ownerLookup)
	defer cancel()
	v, err := get(ctx)
	ok := err == nil

	o.mu.Lock()
	defer o.mu.Unlock()
	if len(o.cache) >= ownerCacheSize {
		o.evict()
	}
	o.cache[key] = ownerAnswer{obj: v, ok: ok, at: o.now()}
	return v, ok
}

// evict drops expired answers, or the oldest if none has expired, so a flood
// of new names never wipes the answers still in use. Called with o.mu held.
func (o *APIOwners) evict() {
	now := o.now()
	var oldest ownerKey
	var at time.Time
	for k, a := range o.cache {
		if now.Sub(a.at) >= ownerTTL {
			delete(o.cache, k)
		} else if at.IsZero() || a.at.Before(at) {
			oldest, at = k, a.at
		}
	}
	if len(o.cache) >= ownerCacheSize {
		delete(o.cache, oldest)
	}
}

// ReplicaSet, Deployment, StatefulSet and DaemonSet look up on the global
// budget only; Run gives pods For(patient) instead.
func (o *APIOwners) ReplicaSet(ns, name string) (*appsv1.ReplicaSet, bool) {
	return o.replicaSet("", ns, name)
}

func (o *APIOwners) Deployment(ns, name string) (*appsv1.Deployment, bool) {
	return o.deployment("", ns, name)
}

func (o *APIOwners) StatefulSet(ns, name string) (*appsv1.StatefulSet, bool) {
	return o.statefulSet("", ns, name)
}

func (o *APIOwners) DaemonSet(ns, name string) (*appsv1.DaemonSet, bool) {
	return o.daemonSet("", ns, name)
}

func (o *APIOwners) replicaSet(patient, ns, name string) (*appsv1.ReplicaSet, bool) {
	return lookup(o, patient, "ReplicaSet", ns, name, func(ctx context.Context) (*appsv1.ReplicaSet, error) {
		return o.client.AppsV1().ReplicaSets(ns).Get(ctx, name, metav1.GetOptions{})
	})
}

func (o *APIOwners) deployment(patient, ns, name string) (*appsv1.Deployment, bool) {
	return lookup(o, patient, "Deployment", ns, name, func(ctx context.Context) (*appsv1.Deployment, error) {
		return o.client.AppsV1().Deployments(ns).Get(ctx, name, metav1.GetOptions{})
	})
}

func (o *APIOwners) statefulSet(patient, ns, name string) (*appsv1.StatefulSet, bool) {
	return lookup(o, patient, "StatefulSet", ns, name, func(ctx context.Context) (*appsv1.StatefulSet, error) {
		return o.client.AppsV1().StatefulSets(ns).Get(ctx, name, metav1.GetOptions{})
	})
}

func (o *APIOwners) daemonSet(patient, ns, name string) (*appsv1.DaemonSet, bool) {
	return lookup(o, patient, "DaemonSet", ns, name, func(ctx context.Context) (*appsv1.DaemonSet, error) {
		return o.client.AppsV1().DaemonSets(ns).Get(ctx, name, metav1.GetOptions{})
	})
}
