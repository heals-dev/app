// Package watch runs Kubernetes informers for pods and deployments and passes
// every symptom detect finds to emit, once detect.Quorum has decided what it
// counts for.
package watch

import (
	"context"
	"errors"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/cache"
)

// Run watches the given namespaces until ctx is done; there must be at
// least one. Each gets informers of its own, so nothing outside them is
// listed or cached. Pods are filtered server-side by the patient label;
// deployments may carry it on their pod template only, so those with it on
// neither are dropped before the cache (Cap). Both caches keep only the
// fields detect reads (slimPod, slimDeployment).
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
//
// podCap and depCap bound how many pods and deployments are cached, per
// patient and namespace and in all (Cap); nil means DefaultPodsPerShare or
// DefaultDeploymentsPerShare a share, as if every patient lived in every
// namespace. Lists are paged and each page capped and slimmed before the
// next (ListPage).
func Run(ctx context.Context, cs, lookups kubernetes.Interface, namespaces []string, patients int,
	allow func(patient, namespace string) bool, podCap, depCap *Cap, emit func(detect.Symptom)) error {
	if len(namespaces) == 0 {
		return errors.New("no namespace to watch")
	}
	now := time.Now
	if podCap == nil {
		podCap = NewPodCap(DefaultPodsPerShare, len(namespaces)*(1+patients), allow, nil)
	}
	if depCap == nil {
		depCap = NewDeploymentCap(DefaultDeploymentsPerShare, len(namespaces)*(1+patients), allow, nil)
	}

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

	podEvents := cache.ResourceEventHandlerFuncs{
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
	}
	depEvents := cache.ResourceEventHandlerFuncs{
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
	}

	var synced []cache.InformerSynced
	var stores []cache.Store
	for _, ns := range namespaces {
		pods := cache.NewSharedIndexInformer(podListWatch(cs, ns, podCap, stubPod(allow)), &corev1.Pod{}, 0, cache.Indexers{})
		if err := pods.SetTransform(stubPod(allow)); err != nil {
			return err
		}
		deps := cache.NewSharedIndexInformer(deploymentListWatch(cs, ns, depCap), &appsv1.Deployment{}, 0, cache.Indexers{})
		if err := deps.SetTransform(slimDeployment); err != nil {
			return err
		}
		if _, err := pods.AddEventHandler(podEvents); err != nil {
			return err
		}
		if _, err := deps.AddEventHandler(depEvents); err != nil {
			return err
		}
		go pods.Run(ctx.Done())
		go deps.Run(ctx.Done())
		synced = append(synced, pods.HasSynced, deps.HasSynced)
		stores = append(stores, deps.GetStore())
	}
	cache.WaitForCacheSync(ctx.Done(), synced...)
	stillStuck(ctx, stores, detect.StuckEvery, now, send)
	return nil
}

// stillStuck reports, every `every` until ctx ends, each cached deployment
// whose rollout is still stuck (detect.StillStuck).
func stillStuck(ctx context.Context, stores []cache.Store, every time.Duration, now func() time.Time, send func([]detect.Symptom)) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			for _, st := range stores {
				var ds []*appsv1.Deployment
				for _, obj := range st.List() {
					if d, ok := obj.(*appsv1.Deployment); ok {
						ds = append(ds, d)
					}
				}
				send(detect.StillStuck(ds, now()))
			}
		}
	}
}

// Bounds on what the caches keep of an object, whatever its size: past
// them detect sees less and confirms less (a pod keeps its own name as its
// source), never more. Every string kept is bounded: names, namespaces,
// label keys and values and selector terms by the API's validation, UIDs
// and resource versions by the API server, and the rest (status text that
// whoever may write the status sets, and the revision annotation) here.
const (
	maxLabels        = 32  // more, and only the patient label is kept
	maxContainers    = 64  // more, and none is kept (a template confirms nothing)
	maxSelectorTerms = 64  // match labels plus expression values; more, and no selector
	maxRefKind       = 63  // an owner reference's fields past these are blanked,
	maxRefName       = 253 // so it names nothing
	maxRefUID        = 128
	maxStatusesKept  = 64  // container statuses kept per pod
	maxText          = 128 // a phase, condition type or status, or reason; cut past it
	maxStatusName    = 253 // a container status's name; cut past it (it then matches no container)
	maxImage         = 512 // a container status's image, for the symptom's data; cut past it
	maxRevision      = 20  // digits of a revision; a longer or non-decimal one is dropped
)

// cut is s, or its first n bytes (back to a whole UTF-8 character), copied,
// so the cache never holds on to the rest.
func cut(s string, n int) string {
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return strings.Clone(s[:n])
}

// slimPod keeps only the pod fields detect reads, so the cache holds no
// managedFields, annotations, volumes, env or messages, whatever their size.
// Containers keep their name and a digest of image, command and args
// (detect.Digested); labels, the controller reference, containers and
// statuses are bounded. Other objects (a tombstone) pass unchanged.
func slimPod(obj any) (any, error) {
	p, ok := obj.(*corev1.Pod)
	if !ok {
		return obj, nil
	}
	out := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name: p.Name, Namespace: p.Namespace, UID: p.UID, ResourceVersion: p.ResourceVersion,
			Labels: boundLabels(p.Labels), OwnerReferences: controllerRef(p.OwnerReferences), DeletionTimestamp: p.DeletionTimestamp,
		},
		Spec:   corev1.PodSpec{Containers: slimContainers(p.Spec.Containers)},
		Status: corev1.PodStatus{Phase: corev1.PodPhase(cut(string(p.Status.Phase), maxText))},
	}
	for _, c := range p.Status.Conditions {
		if c.Type == corev1.PodReady { // the first only, as detect reads it
			out.Status.Conditions = []corev1.PodCondition{{Type: c.Type, Status: corev1.ConditionStatus(cut(string(c.Status), maxText))}}
			break
		}
	}
	for _, c := range p.Status.ContainerStatuses[:min(len(p.Status.ContainerStatuses), maxStatusesKept)] {
		cs := corev1.ContainerStatus{Name: cut(c.Name, maxStatusName), Image: cut(c.Image, maxImage), Ready: c.Ready, RestartCount: c.RestartCount}
		if w := c.State.Waiting; w != nil {
			cs.State.Waiting = &corev1.ContainerStateWaiting{Reason: cut(w.Reason, maxText)}
		}
		if t := c.LastTerminationState.Terminated; t != nil {
			cs.LastTerminationState.Terminated = &corev1.ContainerStateTerminated{Reason: cut(t.Reason, maxText), ExitCode: t.ExitCode}
		}
		out.Status.ContainerStatuses = append(out.Status.ContainerStatuses, cs)
	}
	return out, nil
}

// stubPod is slimPod, then, for a pod allow refuses, without what only owner
// lookups read (they never run for it): containers, owner references, and
// labels but the patient's.
func stubPod(allow func(patient, namespace string) bool) func(any) (any, error) {
	return func(obj any) (any, error) {
		out, err := slimPod(obj)
		p, ok := out.(*corev1.Pod)
		if err != nil || !ok {
			return out, err
		}
		if patient, ok := detect.Patient(p.Labels); !ok || !allow(patient, p.Namespace) {
			p.Spec.Containers, p.OwnerReferences = nil, nil
			p.Labels = onlyPatient(p.Labels)
		}
		return p, nil
	}
}

// boundLabels is l, or only its patient label past maxLabels.
func boundLabels(l map[string]string) map[string]string {
	if len(l) <= maxLabels {
		return l
	}
	return onlyPatient(l)
}

func onlyPatient(l map[string]string) map[string]string {
	if v, ok := l[detect.PatientLabel]; ok {
		return map[string]string{detect.PatientLabel: v}
	}
	return nil
}

// controllerRef keeps only the controller reference, the one detect follows,
// with its kind, name and UID; a field past its bound is blanked, so the
// reference names nothing detect can confirm.
func controllerRef(refs []metav1.OwnerReference) []metav1.OwnerReference {
	for _, r := range refs {
		if r.Controller == nil || !*r.Controller {
			continue
		}
		out := metav1.OwnerReference{Kind: r.Kind, Name: r.Name, UID: r.UID, Controller: r.Controller}
		if len(out.Kind) > maxRefKind || len(out.Name) > maxRefName || len(out.UID) > maxRefUID {
			out.Kind, out.Name, out.UID = "", "", ""
		}
		return []metav1.OwnerReference{out}
	}
	return nil
}

// slimContainers keeps each container's name and digest (detect.Digested);
// none past maxContainers.
func slimContainers(cs []corev1.Container) []corev1.Container {
	if len(cs) > maxContainers {
		return nil
	}
	var out []corev1.Container
	for _, c := range cs {
		out = append(out, detect.Digested(c))
	}
	return out
}

// slimSelector is sel, or nil (it selects nothing) past maxSelectorTerms.
func slimSelector(sel *metav1.LabelSelector) *metav1.LabelSelector {
	if sel == nil {
		return nil
	}
	terms := len(sel.MatchLabels)
	for _, e := range sel.MatchExpressions {
		terms += 1 + len(e.Values)
	}
	if terms > maxSelectorTerms {
		return nil
	}
	return sel
}

// slimTemplate keeps a pod template's labels and containers, bounded.
func slimTemplate(t corev1.PodTemplateSpec) corev1.PodTemplateSpec {
	return corev1.PodTemplateSpec{
		ObjectMeta: metav1.ObjectMeta{Labels: boundLabels(t.Labels)},
		Spec:       corev1.PodSpec{Containers: slimContainers(t.Spec.Containers)},
	}
}

// revision keeps only the revision annotation, and only a decimal number of
// at most maxRevision digits, as the Deployment controller writes it.
func revision(annotations map[string]string) map[string]string {
	r, ok := annotations[detect.RevisionAnnotation]
	if !ok || r == "" || len(r) > maxRevision || strings.Trim(r, "0123456789") != "" {
		return nil
	}
	return map[string]string{detect.RevisionAnnotation: r}
}

// slimDeployment keeps only the deployment fields detect reads, for the
// informer and owner lookups alike: its labels, selector and replicas, its
// template's labels and containers (bounded, as slimPod's), its revision and
// its first Progressing condition's status and reason (bounded), the one
// detect reads.
func slimDeployment(obj any) (any, error) {
	d, ok := obj.(*appsv1.Deployment)
	if !ok || d == nil {
		return obj, nil
	}
	out := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{
			Name: d.Name, Namespace: d.Namespace, UID: d.UID, ResourceVersion: d.ResourceVersion,
			Labels: boundLabels(d.Labels), Annotations: revision(d.Annotations),
		},
		Spec: appsv1.DeploymentSpec{Selector: slimSelector(d.Spec.Selector), Replicas: d.Spec.Replicas, Template: slimTemplate(d.Spec.Template)},
	}
	for _, c := range d.Status.Conditions {
		if c.Type == appsv1.DeploymentProgressing {
			out.Status.Conditions = []appsv1.DeploymentCondition{{Type: c.Type,
				Status: corev1.ConditionStatus(cut(string(c.Status), maxText)), Reason: cut(c.Reason, maxText)}}
			break
		}
	}
	return out, nil
}

// slimReplicaSet, slimStatefulSet and slimDaemonSet keep only the fields
// detect reads of an owner the API returns, so the owner cache holds no more
// than that, whatever the object's size.
func slimReplicaSet(rs *appsv1.ReplicaSet) *appsv1.ReplicaSet {
	return &appsv1.ReplicaSet{
		ObjectMeta: slimOwnerMeta(rs.ObjectMeta),
		Spec:       appsv1.ReplicaSetSpec{Selector: slimSelector(rs.Spec.Selector), Template: slimTemplate(rs.Spec.Template)},
	}
}

func slimStatefulSet(ss *appsv1.StatefulSet) *appsv1.StatefulSet {
	return &appsv1.StatefulSet{
		ObjectMeta: slimOwnerMeta(ss.ObjectMeta),
		Spec:       appsv1.StatefulSetSpec{Selector: slimSelector(ss.Spec.Selector), Template: slimTemplate(ss.Spec.Template)},
	}
}

func slimDaemonSet(ds *appsv1.DaemonSet) *appsv1.DaemonSet {
	return &appsv1.DaemonSet{
		ObjectMeta: slimOwnerMeta(ds.ObjectMeta),
		Spec:       appsv1.DaemonSetSpec{Selector: slimSelector(ds.Spec.Selector), Template: slimTemplate(ds.Spec.Template)},
	}
}

func slimOwnerMeta(m metav1.ObjectMeta) metav1.ObjectMeta {
	return metav1.ObjectMeta{
		Name: m.Name, Namespace: m.Namespace, UID: m.UID,
		Annotations: revision(m.Annotations), OwnerReferences: controllerRef(m.OwnerReferences),
	}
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
// keeps the pod's own name as its source. Answers keep only the fields
// detect reads (slimDeployment, slimReplicaSet, ...); expired ones go on
// every insert, and at most ownerCacheSize are kept: past it the oldest goes.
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

// lookup answers from the cache, or gets the object and keeps slim of it
// (only the fields detect reads).
func lookup[T any](o *APIOwners, patient, kind, ns, name string, get func(context.Context) (*T, error), slim func(*T) *T) (*T, bool) {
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
	ok := err == nil && v != nil
	if ok {
		v = slim(v)
	} else {
		v = nil
	}

	o.mu.Lock()
	defer o.mu.Unlock()
	o.evict()
	o.cache[key] = ownerAnswer{obj: v, ok: ok, at: o.now()}
	return v, ok
}

// evict drops expired answers, on every insert, and then the oldest if the
// cache is still full, so a flood of new names never wipes the answers still
// in use. Called with o.mu held.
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
	}, slimReplicaSet)
}

func (o *APIOwners) deployment(patient, ns, name string) (*appsv1.Deployment, bool) {
	return lookup(o, patient, "Deployment", ns, name, func(ctx context.Context) (*appsv1.Deployment, error) {
		return o.client.AppsV1().Deployments(ns).Get(ctx, name, metav1.GetOptions{})
	}, func(d *appsv1.Deployment) *appsv1.Deployment {
		out, _ := slimDeployment(d)
		return out.(*appsv1.Deployment)
	})
}

func (o *APIOwners) statefulSet(patient, ns, name string) (*appsv1.StatefulSet, bool) {
	return lookup(o, patient, "StatefulSet", ns, name, func(ctx context.Context) (*appsv1.StatefulSet, error) {
		return o.client.AppsV1().StatefulSets(ns).Get(ctx, name, metav1.GetOptions{})
	}, slimStatefulSet)
}

func (o *APIOwners) daemonSet(patient, ns, name string) (*appsv1.DaemonSet, bool) {
	return lookup(o, patient, "DaemonSet", ns, name, func(ctx context.Context) (*appsv1.DaemonSet, error) {
		return o.client.AppsV1().DaemonSets(ns).Get(ctx, name, metav1.GetOptions{})
	}, slimDaemonSet)
}
