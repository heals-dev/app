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
func Run(ctx context.Context, cs, lookups kubernetes.Interface, namespace string,
	allow func(patient, namespace string) bool, emit func(detect.Symptom)) error {
	now := time.Now

	pods := informers.NewSharedInformerFactoryWithOptions(cs, 0,
		informers.WithNamespace(namespace),
		informers.WithTweakListOptions(func(o *metav1.ListOptions) { o.LabelSelector = detect.PatientLabel }),
	).Core().V1().Pods().Informer()

	deps := informers.NewSharedInformerFactoryWithOptions(cs, 0, informers.WithNamespace(namespace)).
		Apps().V1().Deployments().Informer()

	api := NewAPIOwners(ctx, lookups)
	owners := func(p *corev1.Pod) detect.Owners {
		if patient, ok := detect.Patient(p.Labels); ok && allow(patient, p.Namespace) {
			return api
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
// flapping costs at most one lookup per owner per ownerTTL. Lookups across
// all owners have one budget too, a token bucket of OwnerLookupsPerSecond
// with bursts of OwnerLookupBurst: past it a lookup is skipped and counts as
// "not there", so the symptom keeps the pod's own name as its source. At
// most ownerCacheSize answers are kept; past it the oldest goes.
type APIOwners struct {
	ctx    context.Context
	client kubernetes.Interface
	now    func() time.Time

	mu     sync.Mutex
	cache  map[ownerKey]ownerAnswer
	tokens float64
	filled time.Time // when tokens was last topped up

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

	// OwnerLookupsPerSecond and OwnerLookupBurst are the global lookup
	// budget; the lookup client's own rate limit is set to match (main).
	OwnerLookupsPerSecond = 2
	OwnerLookupBurst      = 20
)

// NewAPIOwners returns owners that look up with client until ctx is done.
func NewAPIOwners(ctx context.Context, client kubernetes.Interface) *APIOwners {
	return &APIOwners{ctx: ctx, client: client, now: time.Now, cache: map[ownerKey]ownerAnswer{}, tokens: OwnerLookupBurst}
}

// take spends a token of the lookup budget, if there is one. Called with
// o.mu held.
func (o *APIOwners) take() bool {
	now := o.now()
	if !o.filled.IsZero() {
		o.tokens = min(OwnerLookupBurst, o.tokens+now.Sub(o.filled).Seconds()*OwnerLookupsPerSecond)
	}
	o.filled = now
	if o.tokens < 1 {
		return false
	}
	o.tokens--
	return true
}

func lookup[T any](o *APIOwners, kind, ns, name string, get func(context.Context) (*T, error)) (*T, bool) {
	key := ownerKey{kind, ns, name}
	o.mu.Lock()
	a, hit := o.cache[key]
	if hit && o.now().Sub(a.at) < ownerTTL {
		o.mu.Unlock()
		v, _ := a.obj.(*T)
		return v, a.ok
	}
	if !o.take() {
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

func (o *APIOwners) ReplicaSet(ns, name string) (*appsv1.ReplicaSet, bool) {
	return lookup(o, "ReplicaSet", ns, name, func(ctx context.Context) (*appsv1.ReplicaSet, error) {
		return o.client.AppsV1().ReplicaSets(ns).Get(ctx, name, metav1.GetOptions{})
	})
}

func (o *APIOwners) Deployment(ns, name string) (*appsv1.Deployment, bool) {
	return lookup(o, "Deployment", ns, name, func(ctx context.Context) (*appsv1.Deployment, error) {
		return o.client.AppsV1().Deployments(ns).Get(ctx, name, metav1.GetOptions{})
	})
}

func (o *APIOwners) StatefulSet(ns, name string) (*appsv1.StatefulSet, bool) {
	return lookup(o, "StatefulSet", ns, name, func(ctx context.Context) (*appsv1.StatefulSet, error) {
		return o.client.AppsV1().StatefulSets(ns).Get(ctx, name, metav1.GetOptions{})
	})
}

func (o *APIOwners) DaemonSet(ns, name string) (*appsv1.DaemonSet, bool) {
	return lookup(o, "DaemonSet", ns, name, func(ctx context.Context) (*appsv1.DaemonSet, error) {
		return o.client.AppsV1().DaemonSets(ns).Get(ctx, name, metav1.GetOptions{})
	})
}
