package watch

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
	"k8s.io/client-go/tools/cache"
)

func allowAll(string, string) bool { return true }

type sink struct {
	mu  sync.Mutex
	got []detect.Symptom
}

func (s *sink) emit(sym detect.Symptom) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.got = append(s.got, sym)
}

func (s *sink) wait(t *testing.T, n int) []detect.Symptom {
	t.Helper()
	for i := 0; i < 250; i++ {
		s.mu.Lock()
		if len(s.got) >= n {
			out := append([]detect.Symptom(nil), s.got...)
			s.mu.Unlock()
			return out
		}
		s.mu.Unlock()
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("want %d symptoms, got %d", n, len(s.got))
	return nil
}

func TestInformersTurnChangesIntoSymptoms(t *testing.T) {
	cs := fake.NewClientset()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	s := &sink{}
	done := make(chan error, 1)
	go func() { done <- Run(ctx, cs, cs, []string{"shop"}, 1, allowAll, nil, nil, s.emit) }()

	labels := map[string]string{detect.PatientLabel: "checkout"}
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-1", Namespace: "shop", Labels: labels},
		Status: corev1.PodStatus{Phase: corev1.PodRunning, ContainerStatuses: []corev1.ContainerStatus{
			{Name: "app", State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "CrashLoopBackOff"}}},
		}},
	}
	time.Sleep(100 * time.Millisecond) // let informers start
	if _, err := cs.CoreV1().Pods("shop").Create(ctx, pod, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	got := s.wait(t, 1)
	if got[0].Kind != "crash" || got[0].Reason != "CrashLoopBackOff" || got[0].Source != "pod/checkout-1" {
		t.Errorf("add: %+v", got[0])
	}

	pod.Status.ContainerStatuses[0].RestartCount = 1
	if _, err := cs.CoreV1().Pods("shop").UpdateStatus(ctx, pod, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	got = s.wait(t, 2)
	if got[1].Kind != "crash" || got[1].Reason != "Restarted" {
		t.Errorf("update: %+v", got[1])
	}

	dep := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", Labels: labels}}
	if _, err := cs.AppsV1().Deployments("shop").Create(ctx, dep, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	dep.Status.Conditions = []appsv1.DeploymentCondition{{Type: appsv1.DeploymentProgressing, Reason: "ProgressDeadlineExceeded"}}
	if _, err := cs.AppsV1().Deployments("shop").UpdateStatus(ctx, dep, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	got = s.wait(t, 3)
	if got[2].Subject != "rollout" {
		t.Errorf("rollout: %+v", got[2])
	}

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Errorf("Run: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Run did not stop")
	}
}

// The source of a pod's symptom comes from its controller chain as the API
// holds it; a pod naming a ReplicaSet the API doesn't have gets its own name.
func TestTheSourceIsTheWorkloadTheAPIConfirms(t *testing.T) {
	ctx := context.Background()
	ctrl := true
	podLabels := map[string]string{detect.PatientLabel: "checkout", "pod-template-hash": "7f9c"}

	dep := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", UID: "dep-uid",
			Annotations: map[string]string{"deployment.kubernetes.io/revision": "3"}},
		Spec: appsv1.DeploymentSpec{Selector: &metav1.LabelSelector{
			MatchLabels: map[string]string{detect.PatientLabel: "checkout"},
		}},
	}
	rs := &appsv1.ReplicaSet{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-7f9c", Namespace: "shop", UID: "rs-uid",
			Annotations:     map[string]string{"deployment.kubernetes.io/revision": "3"},
			OwnerReferences: []metav1.OwnerReference{{Kind: "Deployment", Name: "checkout", UID: "dep-uid", Controller: &ctrl}}},
		Spec: appsv1.ReplicaSetSpec{
			Selector: &metav1.LabelSelector{MatchLabels: podLabels},
			Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: podLabels},
				Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "app", Image: "shop/checkout:2"}}}},
		},
	}
	cs := fake.NewClientset(dep, rs)
	owners := NewAPIOwners(ctx, cs, 1)

	crashing := func(rsName, uid string) *corev1.Pod {
		return &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{Name: "checkout-7f9c-bcdfg", Namespace: "shop", Labels: podLabels,
				OwnerReferences: []metav1.OwnerReference{{Kind: "ReplicaSet", Name: rsName, UID: types.UID(uid), Controller: &ctrl}}},
			Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "app", Image: "shop/checkout:2"}}},
			Status: corev1.PodStatus{Phase: corev1.PodRunning, ContainerStatuses: []corev1.ContainerStatus{
				{Name: "app", State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "CrashLoopBackOff"}}},
			}},
		}
	}

	got := detect.PodSymptoms(nil, crashing("checkout-7f9c", "rs-uid"), owners, time.Now())
	if len(got) != 1 || got[0].Source != "deployment/checkout" {
		t.Fatalf("genuine chain: %+v", got)
	}

	got = detect.PodSymptoms(nil, crashing("payments-1234", "rs-uid"), owners, time.Now())
	if len(got) != 1 || got[0].Source != "pod/checkout-7f9c-bcdfg" {
		t.Fatalf("spoofed chain: %+v", got)
	}

	if _, ok := owners.StatefulSet("shop", "none"); ok {
		t.Error("a missing StatefulSet was found")
	}
	if _, ok := owners.DaemonSet("shop", "none"); ok {
		t.Error("a missing DaemonSet was found")
	}
}

// countGets counts the API GETs of resource on cs.
func countGets(cs *fake.Clientset, resource string) *atomic.Int64 {
	var n atomic.Int64
	cs.PrependReactor("get", resource, func(k8stesting.Action) (bool, runtime.Object, error) {
		n.Add(1)
		return false, nil, nil
	})
	return &n
}

func crashingPod(ns, patient, rsName string) *corev1.Pod {
	ctrl := true
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: rsName + "-x", Namespace: ns,
			Labels:          map[string]string{detect.PatientLabel: patient},
			OwnerReferences: []metav1.OwnerReference{{Kind: "ReplicaSet", Name: rsName, UID: "rs-uid", Controller: &ctrl}}},
		Status: corev1.PodStatus{Phase: corev1.PodRunning, ContainerStatuses: []corev1.ContainerStatus{
			{Name: "app", State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "CrashLoopBackOff"}}},
		}},
	}
}

// A labelled pod in a namespace its patient isn't configured for costs no API
// lookups: its symptom still reaches emit (which drops and counts it), with
// the pod's own name as its source.
func TestPodsOfUnconfiguredPatientsCauseNoOwnerLookups(t *testing.T) {
	cs := fake.NewClientset()
	gets := countGets(cs, "replicasets")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	allow := func(patient, ns string) bool { return patient == "checkout" && ns == "shop" }
	s := &sink{}
	go func() { _ = Run(ctx, cs, cs, []string{"attacker", "shop"}, 1, allow, nil, nil, s.emit) }()
	time.Sleep(100 * time.Millisecond) // let informers start

	var got []detect.Symptom
	for i, p := range []*corev1.Pod{
		crashingPod("attacker", "checkout", "evil"), // configured patient, foreign namespace
		crashingPod("shop", "nobody", "evil2"),      // unknown patient
		crashingPod("shop", "checkout", "checkout"), // configured: looked up
	} {
		if _, err := cs.CoreV1().Pods(p.Namespace).Create(ctx, p, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
		got = s.wait(t, i+1)
	}

	for _, sym := range got[:2] {
		if sym.Source != "pod/"+map[string]string{"attacker": "evil", "shop": "evil2"}[sym.Namespace]+"-x" {
			t.Errorf("source: %+v", sym)
		}
	}
	if n := gets.Load(); n != 1 {
		t.Errorf("replicaset GETs = %d, want 1 (only the configured patient's pod)", n)
	}
}

// Repeated symptoms of the same pod look its owner up once per ownerTTL, and
// the cache stays bounded.
func TestOwnerLookupsAreCachedAndBounded(t *testing.T) {
	cs := fake.NewClientset()
	gets := countGets(cs, "replicasets")
	owners := NewAPIOwners(context.Background(), cs, 2)
	now := time.Unix(0, 0)
	owners.now = func() time.Time { return now }

	pod := crashingPod("shop", "checkout", "checkout")
	for range 100 {
		detect.PodSymptoms(nil, pod, owners, now)
	}
	if n := gets.Load(); n != 1 {
		t.Fatalf("GETs for 100 symptoms = %d, want 1", n)
	}

	now = now.Add(ownerTTL)
	detect.PodSymptoms(nil, pod, owners, now)
	if n := gets.Load(); n != 2 {
		t.Fatalf("GETs after the TTL = %d, want 2", n)
	}

	for i := range 3 * ownerCacheSize {
		owners.ReplicaSet("shop", "rs-"+string(rune('a'+i%26))+time.Duration(i).String())
	}
	if n := len(owners.cache); n > ownerCacheSize {
		t.Errorf("cache holds %d answers, over %d", n, ownerCacheSize)
	}
}

// Lookups across all owners have one budget: past a burst, a pod naming yet
// another owner gets no lookup and keeps its own name as its source; the
// budget refills with time. Lookups use their own client, not the one given
// for informers (and remedies).
func TestOwnerLookupsHaveAGlobalBudget(t *testing.T) {
	cs, lookups := fake.NewClientset(), fake.NewClientset()
	informerGets := countGets(cs, "replicasets")
	gets := countGets(lookups, "replicasets")
	owners := NewAPIOwners(context.Background(), lookups, 2)
	now := time.Unix(0, 0)
	owners.now = func() time.Time { return now }

	for i := range 100 {
		pod := crashingPod("shop", "checkout", fmt.Sprintf("fake-%d", i))
		for _, sym := range detect.PodSymptoms(nil, pod, owners, now) {
			if sym.Source != "pod/"+pod.Name {
				t.Fatalf("source %q", sym.Source)
			}
		}
	}
	if n := gets.Load(); n != OwnerLookupBurst {
		t.Fatalf("GETs for 100 distinct owners = %d, want the burst %d", n, OwnerLookupBurst)
	}
	if n := owners.Skipped.Load(); n != 100-OwnerLookupBurst {
		t.Fatalf("skipped = %d, want %d", n, 100-OwnerLookupBurst)
	}

	now = now.Add(time.Second)
	for i := range 10 {
		owners.ReplicaSet("shop", fmt.Sprintf("later-%d", i))
	}
	if n := gets.Load(); n != OwnerLookupBurst+OwnerLookupsPerSecond {
		t.Fatalf("GETs a second later = %d, want %d", n, OwnerLookupBurst+OwnerLookupsPerSecond)
	}
	if n := informerGets.Load(); n != 0 {
		t.Fatalf("lookups used the informers' client: %d GETs", n)
	}
}

// Each patient's pods have a budget of their own: one patient's pods naming
// owner after owner can't use up the lookups of another patient's pods. All
// patients together stay within the global budget.
func TestOwnerLookupsHaveAPerPatientBudget(t *testing.T) {
	lookups := fake.NewClientset()
	gets := countGets(lookups, "replicasets")
	owners := NewAPIOwners(context.Background(), lookups, 2)
	now := time.Unix(0, 0)
	owners.now = func() time.Time { return now }

	attacker := owners.For("attacker")
	for i := range 100 {
		pod := crashingPod("evil", "attacker", fmt.Sprintf("fake-%d", i))
		detect.PodSymptoms(nil, pod, attacker, now)
	}
	if n := gets.Load(); n != PatientLookupBurst {
		t.Fatalf("one patient's GETs = %d, want its burst %d", n, PatientLookupBurst)
	}

	// Another patient's pods are still looked up.
	checkout := owners.For("checkout")
	for i := range 5 {
		checkout.ReplicaSet("shop", fmt.Sprintf("rs-%d", i))
	}
	if n := gets.Load(); n != PatientLookupBurst+5 {
		t.Fatalf("GETs for another patient = %d, want %d", n, PatientLookupBurst+5)
	}

	// Many patients together: the global budget.
	for i := range 100 {
		owners.For(fmt.Sprintf("p%d", i)).ReplicaSet("shop", fmt.Sprintf("many-%d", i))
	}
	if n := gets.Load(); n != OwnerLookupBurst {
		t.Fatalf("GETs for all patients = %d, want the global burst %d", n, OwnerLookupBurst)
	}

	// Each budget refills with time.
	now = now.Add(time.Second)
	attacker.ReplicaSet("evil", "after-a-second")
	if n := gets.Load(); n != OwnerLookupBurst+1 {
		t.Fatalf("GETs a second later = %d, want %d", n, OwnerLookupBurst+1)
	}
}

// The global budget holds every configured patient's share at once: two
// patients' pods using up their own shares leave a third patient its own.
func TestPatientsFloodingLookupsLeaveTheOthersTheirShare(t *testing.T) {
	lookups := fake.NewClientset()
	gets := countGets(lookups, "replicasets")
	owners := NewAPIOwners(context.Background(), lookups, 3)
	now := time.Unix(0, 0)
	owners.now = func() time.Time { return now }

	flood := func(round int) {
		for _, p := range []string{"evil-a", "evil-b"} {
			for i := range 100 {
				owners.For(p).ReplicaSet("evil", fmt.Sprintf("%s-%d-%d", p, round, i))
			}
		}
	}
	flood(0)
	before := gets.Load()
	for i := range PatientLookupBurst {
		owners.For("checkout").ReplicaSet("shop", fmt.Sprintf("rs-%d", i))
		if gets.Load() != before+int64(i)+1 {
			t.Fatalf("lookup %d of the third patient was skipped (%d GETs)", i, gets.Load()-before)
		}
	}

	// A second later the flooders have refilled their shares and use them
	// again; the third patient still gets its own.
	now = now.Add(time.Second)
	flood(1)
	before = gets.Load()
	owners.For("checkout").ReplicaSet("shop", "later")
	if gets.Load() != before+1 {
		t.Fatal("the third patient's lookup was skipped a second later")
	}

	if perSec, burst := LookupBudget(3); perSec != 3 || burst != 30 {
		t.Fatalf("budget for 3 patients: %v/s, burst %d", perSec, burst)
	}
	if perSec, burst := LookupBudget(1); perSec != OwnerLookupsPerSecond || burst != OwnerLookupBurst {
		t.Fatalf("budget for 1 patient: %v/s, burst %d", perSec, burst)
	}
}

// A full cache drops its oldest answer, never every answer still in use.
func TestAFullOwnerCacheDropsTheOldest(t *testing.T) {
	owners := NewAPIOwners(context.Background(), fake.NewClientset(), 1)
	now := time.Unix(0, 0)
	owners.now = func() time.Time { return now }
	for i := range ownerCacheSize {
		owners.cache[ownerKey{"ReplicaSet", "shop", fmt.Sprint(i)}] = ownerAnswer{at: now.Add(time.Duration(i))}
	}
	now = now.Add(time.Second)
	owners.ReplicaSet("shop", "new")
	if _, ok := owners.cache[ownerKey{"ReplicaSet", "shop", "0"}]; ok {
		t.Fatal("the oldest answer is still there")
	}
	if n := len(owners.cache); n != ownerCacheSize {
		t.Fatalf("cache holds %d, want %d", n, ownerCacheSize)
	}
}

// Run passes pod symptoms through a quorum: one pod of a two-replica
// Deployment speaks for itself; a second one reporting the same symptom
// speaks for the Deployment.
func TestRunNeedsAQuorumForADeployment(t *testing.T) {
	ctrl := true
	replicas := int32(2)
	podLabels := map[string]string{detect.PatientLabel: "checkout", "pod-template-hash": "7f9c"}
	rev := map[string]string{"deployment.kubernetes.io/revision": "3"}
	dep := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", UID: "dep-uid", Annotations: rev},
		Spec: appsv1.DeploymentSpec{Replicas: &replicas, Selector: &metav1.LabelSelector{
			MatchLabels: map[string]string{detect.PatientLabel: "checkout"},
		}},
	}
	rs := &appsv1.ReplicaSet{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-7f9c", Namespace: "shop", UID: "rs-uid", Annotations: rev,
			OwnerReferences: []metav1.OwnerReference{{Kind: "Deployment", Name: "checkout", UID: "dep-uid", Controller: &ctrl}}},
		Spec: appsv1.ReplicaSetSpec{
			Selector: &metav1.LabelSelector{MatchLabels: podLabels},
			Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: podLabels},
				Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "app", Image: "shop/checkout:2"}}}},
		},
	}
	cs := fake.NewClientset(dep, rs)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &sink{}
	go func() { _ = Run(ctx, cs, cs, []string{"shop"}, 1, allowAll, nil, nil, s.emit) }()
	time.Sleep(100 * time.Millisecond) // let informers start

	crash := func(name string) {
		t.Helper()
		p := &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "shop", UID: types.UID(name), Labels: podLabels,
				OwnerReferences: []metav1.OwnerReference{{Kind: "ReplicaSet", Name: "checkout-7f9c", UID: "rs-uid", Controller: &ctrl}}},
			Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "app", Image: "shop/checkout:2"}}},
			Status: corev1.PodStatus{Phase: corev1.PodRunning, ContainerStatuses: []corev1.ContainerStatus{
				{Name: "app", State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "CrashLoopBackOff"}}},
			}},
		}
		if _, err := cs.CoreV1().Pods("shop").Create(ctx, p, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
	}

	crash("checkout-7f9c-bcdfg")
	if got := s.wait(t, 1); got[0].Source != "pod/checkout-7f9c-bcdfg" || got[0].Vote != nil {
		t.Errorf("one pod: %+v", got[0])
	}
	crash("checkout-7f9c-zzzzz")
	if got := s.wait(t, 2); got[1].Source != "deployment/checkout" {
		t.Errorf("two pods: %+v", got[1])
	}
}

// Only the namespaces given are listed and watched, each on its own: nothing
// elsewhere reaches the cache, and no list or watch spans the cluster.
func TestOnlyTheGivenNamespacesAreWatched(t *testing.T) {
	cs := fake.NewClientset()
	var mu sync.Mutex
	seen := map[string]bool{}
	for _, verb := range []string{"list", "watch"} {
		cs.PrependReactor(verb, "*", func(a k8stesting.Action) (bool, runtime.Object, error) {
			mu.Lock()
			defer mu.Unlock()
			seen[a.GetVerb()+" "+a.GetResource().Resource+" "+a.GetNamespace()] = true
			return false, nil, nil
		})
	}
	if err := Run(context.Background(), cs, cs, nil, 1, allowAll, nil, nil, func(detect.Symptom) {}); err == nil {
		t.Fatal("Run with no namespace must refuse, not watch everything")
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &sink{}
	go func() { _ = Run(ctx, cs, cs, []string{"pay", "shop"}, 2, allowAll, nil, nil, s.emit) }()
	time.Sleep(200 * time.Millisecond) // let informers start
	for _, p := range []*corev1.Pod{crashingPod("elsewhere", "checkout", "evil"), crashingPod("shop", "checkout", "checkout")} {
		if _, err := cs.CoreV1().Pods(p.Namespace).Create(ctx, p, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	s.wait(t, 1)
	time.Sleep(200 * time.Millisecond)
	s.mu.Lock()
	got := append([]detect.Symptom(nil), s.got...)
	s.mu.Unlock()
	if len(got) != 1 || got[0].Namespace != "shop" {
		t.Errorf("symptoms: %+v", got)
	}

	mu.Lock()
	defer mu.Unlock()
	for _, want := range []string{"list pods pay", "list pods shop", "list deployments pay", "list deployments shop"} {
		if !seen[want] {
			t.Errorf("no %q", want)
		}
	}
	for k := range seen {
		if strings.HasSuffix(k, " ") || strings.HasSuffix(k, " elsewhere") {
			t.Errorf("outside the given namespaces: %q", k)
		}
	}
}

// The caches keep only what detect reads: managedFields, annotations, env
// and messages are dropped, whatever their size, and detect finds the same
// symptoms in the slim objects as in the full ones.
func TestTheCachesKeepOnlyWhatDetectReads(t *testing.T) {
	big := strings.Repeat("x", 200_000)
	ctrl := true
	full := func(restarts int32, ready corev1.ConditionStatus) *corev1.Pod {
		return &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{Name: "checkout-7f9c-bcdfg", Namespace: "shop", UID: "p1", ResourceVersion: "9",
				Labels:          map[string]string{detect.PatientLabel: "checkout"},
				Annotations:     map[string]string{"big": big},
				ManagedFields:   []metav1.ManagedFieldsEntry{{Manager: big}},
				OwnerReferences: []metav1.OwnerReference{{Kind: "ReplicaSet", Name: "checkout-7f9c", UID: "rs-uid", Controller: &ctrl}}},
			Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "app", Image: "shop/checkout:2", Args: []string{"serve"},
				Env: []corev1.EnvVar{{Name: "BIG", Value: big}}}}},
			Status: corev1.PodStatus{Phase: corev1.PodRunning, Message: big,
				Conditions: []corev1.PodCondition{{Type: corev1.PodReady, Status: ready, Message: big}},
				ContainerStatuses: []corev1.ContainerStatus{{Name: "app", Image: "shop/checkout:2", RestartCount: restarts,
					State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "CrashLoopBackOff", Message: big}},
					LastTerminationState: corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{
						Reason: "OOMKilled", ExitCode: 137, Message: big}}}}},
		}
	}
	slim := func(p *corev1.Pod) *corev1.Pod {
		out, err := slimPod(p)
		if err != nil {
			t.Fatal(err)
		}
		again, _ := slimPod(out)
		if fmt.Sprint(again) != fmt.Sprint(out) {
			t.Fatal("slimPod is not idempotent")
		}
		return out.(*corev1.Pod)
	}
	old, cur := full(1, corev1.ConditionTrue), full(2, corev1.ConditionFalse)
	sOld, sCur := slim(old), slim(cur)
	if size := len(fmt.Sprint(sCur)); size > 4096 {
		t.Errorf("slim pod still %d bytes", size)
	}
	at := time.Unix(0, 0)
	for _, owners := range []detect.Owners{nil, NewAPIOwners(context.Background(), fake.NewClientset(), 1)} {
		for _, o := range [][2]*corev1.Pod{{nil, nil}, {old, sOld}} {
			want := detect.PodSymptoms(o[0], cur, owners, at)
			got := detect.PodSymptoms(o[1], sCur, owners, at)
			if len(want) == 0 || fmt.Sprint(got) != fmt.Sprint(want) {
				t.Errorf("slim pod symptoms %+v, want %+v", got, want)
			}
		}
	}

	dep := func(stuck bool) *appsv1.Deployment {
		d := &appsv1.Deployment{
			ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", ResourceVersion: "3",
				Annotations:   map[string]string{detect.RevisionAnnotation: "4", "big": big},
				ManagedFields: []metav1.ManagedFieldsEntry{{Manager: big}}},
			Spec: appsv1.DeploymentSpec{Template: corev1.PodTemplateSpec{
				ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{detect.PatientLabel: "checkout"}, Annotations: map[string]string{"big": big}},
				Spec:       corev1.PodSpec{Containers: []corev1.Container{{Name: "app", Env: []corev1.EnvVar{{Name: "BIG", Value: big}}}}}}},
		}
		if stuck {
			d.Status.Conditions = []appsv1.DeploymentCondition{{Type: appsv1.DeploymentProgressing, Reason: "ProgressDeadlineExceeded", Message: big}}
		}
		return d
	}
	slimDep := func(d *appsv1.Deployment) *appsv1.Deployment {
		out, err := slimDeployment(d)
		if err != nil {
			t.Fatal(err)
		}
		return out.(*appsv1.Deployment)
	}
	sd := slimDep(dep(true))
	if size := len(fmt.Sprint(sd)); size > 4096 {
		t.Errorf("slim deployment still %d bytes", size)
	}
	want := detect.DeploymentSymptoms(dep(false), dep(true), at)
	got := detect.DeploymentSymptoms(slimDep(dep(false)), sd, at)
	if len(want) != 1 || fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("slim deployment symptoms %+v, want %+v", got, want)
	}
	if tomb, _ := slimPod(cache.DeletedFinalStateUnknown{Key: "shop/x"}); tomb == nil {
		t.Error("a tombstone must pass through")
	}
}

// bigChain is a Deployment, its current ReplicaSet and a crashing pod of it
// whose container runs args of about 1 MB, and whose objects carry 1 MB of
// annotations and labels besides.
func bigChain() (*appsv1.Deployment, *appsv1.ReplicaSet, *corev1.Pod) {
	big := strings.Repeat("x", 1<<20)
	ctrl := true
	podLabels := map[string]string{detect.PatientLabel: "checkout", "pod-template-hash": "7f9c"}
	containers := []corev1.Container{{Name: "app", Image: "shop/checkout:2", Command: []string{big}, Args: []string{big}}}
	dep := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", UID: "dep-uid",
			Annotations: map[string]string{detect.RevisionAnnotation: "3", "big": big}},
		Spec: appsv1.DeploymentSpec{
			Selector: &metav1.LabelSelector{MatchLabels: map[string]string{detect.PatientLabel: "checkout"}},
			Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: podLabels, Annotations: map[string]string{"big": big}},
				Spec: corev1.PodSpec{Containers: containers}},
		},
	}
	rs := &appsv1.ReplicaSet{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-7f9c", Namespace: "shop", UID: "rs-uid",
			Annotations:     map[string]string{detect.RevisionAnnotation: "3", "big": big},
			OwnerReferences: []metav1.OwnerReference{{Kind: "Deployment", Name: "checkout", UID: "dep-uid", Controller: &ctrl}}},
		Spec: appsv1.ReplicaSetSpec{
			Selector: &metav1.LabelSelector{MatchLabels: podLabels},
			Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: podLabels, Annotations: map[string]string{"big": big}},
				Spec: corev1.PodSpec{Containers: containers}},
		},
	}
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-7f9c-bcdfg", Namespace: "shop", UID: "p1", Labels: podLabels,
			OwnerReferences: []metav1.OwnerReference{{Kind: "ReplicaSet", Name: "checkout-7f9c", UID: "rs-uid", Controller: &ctrl}}},
		Spec: corev1.PodSpec{Containers: containers},
		Status: corev1.PodStatus{Phase: corev1.PodRunning, ContainerStatuses: []corev1.ContainerStatus{
			{Name: "app", State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "CrashLoopBackOff"}}},
		}},
	}
	return dep, rs, pod
}

// What a pod's creator controls is bounded in the pod cache: a container's
// image, command and args are kept as a digest (and still confirm the
// template), labels past the bound leave only the patient label, only the
// controller reference is kept and a reference too large names nothing, and
// a pod allow refuses is cut to a stub.
func TestThePodCacheBoundsWhatThePodsCreatorControls(t *testing.T) {
	dep, rs, pod := bigChain()
	slim := func(p *corev1.Pod) *corev1.Pod {
		out, err := slimPod(p)
		if err != nil {
			t.Fatal(err)
		}
		return out.(*corev1.Pod)
	}
	sp := slim(pod)
	if size := len(fmt.Sprint(sp)); size > 4096 {
		t.Fatalf("slim pod with 2 MB of command and args still %d bytes", size)
	}
	owners := NewAPIOwners(context.Background(), fake.NewClientset(dep, rs), 1)
	if got := detect.PodSymptoms(nil, sp, owners, time.Now()); len(got) != 1 || got[0].Source != "deployment/checkout" {
		t.Fatalf("slim pod running the template: %+v", got)
	}

	many := pod.DeepCopy()
	big := strings.Repeat("y", 1<<16)
	for i := range 1000 {
		many.Labels[fmt.Sprint("l", i)] = "v"
		many.OwnerReferences = append(many.OwnerReferences, metav1.OwnerReference{Kind: big, Name: big, UID: types.UID(big)})
	}
	s := slim(many)
	if size := len(fmt.Sprint(s)); size > 4096 {
		t.Fatalf("slim pod with 1000 labels and owner references still %d bytes", size)
	}
	if len(s.Labels) != 1 || s.Labels[detect.PatientLabel] != "checkout" || len(s.OwnerReferences) != 1 || s.OwnerReferences[0].Name != "checkout-7f9c" {
		t.Fatalf("labels %v, owner references %v", s.Labels, s.OwnerReferences)
	}

	huge := pod.DeepCopy()
	huge.OwnerReferences[0].UID = types.UID(big)
	if refs := slim(huge).OwnerReferences; len(refs) != 1 || refs[0].UID != "" || refs[0].Name != "" {
		t.Fatalf("oversized controller reference kept: %d bytes", len(fmt.Sprint(refs)))
	}

	refuse := func(string, string) bool { return false }
	out, _ := stubPod(refuse)(many)
	stub := out.(*corev1.Pod)
	if len(stub.Spec.Containers) != 0 || len(stub.OwnerReferences) != 0 || len(stub.Labels) != 1 || len(stub.Status.ContainerStatuses) != 1 {
		t.Fatalf("stub of a refused pod: %+v", stub)
	}
	if got := detect.PodSymptoms(nil, stub, nil, time.Now()); len(got) != 1 || got[0].Source != "pod/checkout-7f9c-bcdfg" {
		t.Fatalf("stub symptoms: %+v", got)
	}
	if out, _ := stubPod(allowAll)(pod); len(out.(*corev1.Pod).Spec.Containers) != 1 {
		t.Fatal("an allowed pod lost its containers")
	}
}

// The owner cache keeps only what detect reads of each answer, whatever the
// object's size, and drops expired answers on every insert, not only when
// full.
func TestTheOwnerCacheKeepsSlimAnswersAndDropsExpiredOnes(t *testing.T) {
	dep, rs, pod := bigChain()
	owners := NewAPIOwners(context.Background(), fake.NewClientset(dep, rs), 1)
	now := time.Unix(0, 0)
	owners.now = func() time.Time { return now }
	if got := detect.PodSymptoms(nil, pod, owners, now); len(got) != 1 || got[0].Source != "deployment/checkout" {
		t.Fatalf("chain: %+v", got)
	}
	if len(owners.cache) != 2 {
		t.Fatalf("cache holds %d answers, want 2", len(owners.cache))
	}
	for k, a := range owners.cache {
		if size := len(fmt.Sprint(a.obj)); size > 4096 {
			t.Errorf("%v kept at %d bytes", k, size)
		}
	}

	now = now.Add(ownerTTL)
	owners.ReplicaSet("shop", "other")
	if n := len(owners.cache); n != 1 {
		t.Fatalf("after an insert past the TTL the cache holds %d answers, want 1", n)
	}
}

// Every string a slim object keeps is bounded, whatever the object's size:
// status text (image, reasons, phase, condition status, names) is cut, cut
// copies hold none of the rest, only the condition detect reads is kept, and
// a revision that isn't a short decimal number is dropped.
func TestSlimObjectsBoundEveryStringTheyKeep(t *testing.T) {
	big := strings.Repeat("é", 1<<15) // 64 KB, so a cut must find a whole character
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "p", Namespace: "shop", Labels: map[string]string{detect.PatientLabel: "checkout"}},
		Status:     corev1.PodStatus{Phase: corev1.PodPhase(big)},
	}
	for range 10 {
		pod.Status.Conditions = append(pod.Status.Conditions, corev1.PodCondition{Type: corev1.PodReady, Status: corev1.ConditionStatus(big)})
	}
	for range 2 {
		pod.Status.ContainerStatuses = append(pod.Status.ContainerStatuses, corev1.ContainerStatus{Name: big, Image: big,
			State:                corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: big}},
			LastTerminationState: corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{Reason: big}}})
	}
	out, _ := slimPod(pod)
	sp := out.(*corev1.Pod)
	if size := len(fmt.Sprint(sp)); size > 8192 {
		t.Errorf("slim pod with 64 KB status strings still %d bytes", size)
	}
	if len(sp.Status.Conditions) != 1 {
		t.Errorf("%d conditions kept, want 1", len(sp.Status.Conditions))
	}
	if img := sp.Status.ContainerStatuses[0].Image; len(img) == 0 || len(img) > maxImage || !utf8.ValidString(img) {
		t.Errorf("image cut to %d bytes, valid UTF-8 %v", len(img), utf8.ValidString(img))
	}

	dep := func(rev string) *appsv1.Deployment {
		d := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "d", Namespace: "shop",
			Labels: map[string]string{detect.PatientLabel: "checkout"}, Annotations: map[string]string{detect.RevisionAnnotation: rev}}}
		for range 10 {
			d.Status.Conditions = append(d.Status.Conditions,
				appsv1.DeploymentCondition{Type: appsv1.DeploymentProgressing, Status: corev1.ConditionStatus(big), Reason: big},
				appsv1.DeploymentCondition{Type: appsv1.DeploymentConditionType(big), Reason: big})
		}
		out, _ := slimDeployment(d)
		return out.(*appsv1.Deployment)
	}
	for _, rev := range []string{strings.Repeat("7", 1<<16), "12a", "-1", "", " 3", strings.Repeat("9", maxRevision+1)} {
		sd := dep(rev)
		if size := len(fmt.Sprint(sd)); size > 4096 {
			t.Errorf("slim deployment with revision of %d bytes still %d bytes", len(rev), size)
		}
		if sd.Annotations != nil {
			t.Errorf("revision %.30q kept", rev)
		}
	}
	if sd := dep("12"); sd.Annotations[detect.RevisionAnnotation] != "12" || len(sd.Status.Conditions) != 1 {
		t.Errorf("revision 12: annotations %v, %d conditions", sd.Annotations, len(sd.Status.Conditions))
	}
	rs := slimReplicaSet(&appsv1.ReplicaSet{ObjectMeta: metav1.ObjectMeta{Annotations: map[string]string{detect.RevisionAnnotation: big}}})
	if rs.Annotations != nil {
		t.Error("an owner's oversized revision kept")
	}
}

func TestAStuckRolloutIsReportedEveryTick(t *testing.T) {
	stuck := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", Labels: map[string]string{detect.PatientLabel: "checkout"}},
		Status: appsv1.DeploymentStatus{Conditions: []appsv1.DeploymentCondition{
			{Type: appsv1.DeploymentProgressing, Reason: "ProgressDeadlineExceeded"},
		}},
	}
	fine := stuck.DeepCopy()
	fine.Name, fine.Status.Conditions = "cart", nil
	st := cache.NewStore(cache.MetaNamespaceKeyFunc)
	for _, d := range []*appsv1.Deployment{stuck, fine} {
		if err := st.Add(d); err != nil {
			t.Fatal(err)
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	var mu sync.Mutex
	var got []detect.Symptom
	done := make(chan struct{})
	go func() {
		stillStuck(ctx, []cache.Store{st}, time.Millisecond, time.Now, func(s []detect.Symptom) {
			mu.Lock()
			defer mu.Unlock()
			got = append(got, s...)
		})
		close(done)
	}()
	deadline := time.Now().Add(5 * time.Second)
	for {
		mu.Lock()
		n := len(got)
		mu.Unlock()
		if n >= 2 || time.Now().After(deadline) {
			break
		}
		time.Sleep(time.Millisecond)
	}
	cancel()
	<-done
	if len(got) < 2 {
		t.Fatalf("want a report every tick, got %d", len(got))
	}
	for _, s := range got {
		if s.Source != "deployment/checkout" || s.Subject != "rollout" {
			t.Errorf("only the stuck deployment: got %v", s)
		}
	}
}
