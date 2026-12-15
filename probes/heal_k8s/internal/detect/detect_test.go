package detect

import (
	"fmt"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
)

var now = time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)

func ptr[T any](v T) *T { return &v }

// pod builds a labelled pod owned by Deployment "checkout" (via its ReplicaSet).
func pod(statuses ...corev1.ContainerStatus) *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:      "checkout-7f9c-bcdfg",
			Namespace: "shop",
			Labels:    map[string]string{PatientLabel: "checkout", "pod-template-hash": "7f9c"},
			OwnerReferences: []metav1.OwnerReference{
				{Kind: "ReplicaSet", Name: "checkout-7f9c", UID: "rs-uid", Controller: ptr(true)},
			},
		},
		Spec:   corev1.PodSpec{Containers: appContainers()},
		Status: corev1.PodStatus{Phase: corev1.PodRunning, ContainerStatuses: statuses},
	}
}

// appContainers is the template's one container, as pods of it run it.
func appContainers() []corev1.Container {
	return []corev1.Container{{Name: "app", Image: "shop/checkout:2", Args: []string{"serve"}}}
}

func appTemplate(l map[string]string) corev1.PodTemplateSpec {
	return corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: l}, Spec: corev1.PodSpec{Containers: appContainers()}}
}

func running(name string, restarts int32) corev1.ContainerStatus {
	return corev1.ContainerStatus{Name: name, RestartCount: restarts, State: corev1.ContainerState{Running: &corev1.ContainerStateRunning{}}}
}

func waitingFor(name, reason string, restarts int32) corev1.ContainerStatus {
	return corev1.ContainerStatus{Name: name, RestartCount: restarts, Image: "shop/checkout:2", State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: reason}}}
}

func lastTerminated(cs corev1.ContainerStatus, reason string, code int32) corev1.ContainerStatus {
	cs.LastTerminationState = corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{Reason: reason, ExitCode: code}}
	return cs
}

func withReady(p *corev1.Pod, ready bool) *corev1.Pod {
	status := corev1.ConditionFalse
	if ready {
		status = corev1.ConditionTrue
	}
	p.Status.Conditions = []corev1.PodCondition{{Type: corev1.PodReady, Status: status}}
	return p
}

func one(t *testing.T, got []Symptom) Symptom {
	t.Helper()
	if len(got) != 1 {
		t.Fatalf("want 1 symptom, got %d: %v", len(got), got)
	}
	return got[0]
}

// fakeOwners is what the API holds: Deployment checkout controls ReplicaSet
// checkout-7f9c, which selects the pods of pod(); StatefulSet db; and a
// Deployment "payments" that belongs to someone else.
type fakeOwners struct {
	rs  map[string]*appsv1.ReplicaSet
	dep map[string]*appsv1.Deployment
	ss  map[string]*appsv1.StatefulSet
	ds  map[string]*appsv1.DaemonSet
}

func (f fakeOwners) ReplicaSet(_, n string) (*appsv1.ReplicaSet, bool) {
	v, ok := f.rs[n]
	return v, ok
}
func (f fakeOwners) Deployment(_, n string) (*appsv1.Deployment, bool) {
	v, ok := f.dep[n]
	return v, ok
}
func (f fakeOwners) StatefulSet(_, n string) (*appsv1.StatefulSet, bool) {
	v, ok := f.ss[n]
	return v, ok
}
func (f fakeOwners) DaemonSet(_, n string) (*appsv1.DaemonSet, bool) { v, ok := f.ds[n]; return v, ok }

func sel(l map[string]string) *metav1.LabelSelector { return &metav1.LabelSelector{MatchLabels: l} }

var revision4 = map[string]string{"deployment.kubernetes.io/revision": "4"}

func newOwners() fakeOwners {
	tmpl := map[string]string{PatientLabel: "checkout", "pod-template-hash": "7f9c"}
	return fakeOwners{
		rs: map[string]*appsv1.ReplicaSet{
			"checkout-7f9c": {
				ObjectMeta: metav1.ObjectMeta{Name: "checkout-7f9c", UID: "rs-uid", Annotations: revision4, OwnerReferences: []metav1.OwnerReference{
					{Kind: "Deployment", Name: "checkout", UID: "dep-uid", Controller: ptr(true)},
				}},
				Spec: appsv1.ReplicaSetSpec{
					Selector: sel(tmpl),
					Template: appTemplate(tmpl),
				},
			},
		},
		dep: map[string]*appsv1.Deployment{
			"checkout": {
				ObjectMeta: metav1.ObjectMeta{Name: "checkout", UID: "dep-uid", Annotations: revision4},
				Spec:       appsv1.DeploymentSpec{Selector: sel(map[string]string{PatientLabel: "checkout"})},
			},
			"payments": {
				ObjectMeta: metav1.ObjectMeta{Name: "payments", UID: "pay-uid"},
				Spec:       appsv1.DeploymentSpec{Selector: sel(map[string]string{"app": "payments"})},
			},
		},
		ss: map[string]*appsv1.StatefulSet{
			"db": {
				ObjectMeta: metav1.ObjectMeta{Name: "db", UID: "ss-uid"},
				Spec: appsv1.StatefulSetSpec{Selector: sel(map[string]string{PatientLabel: "checkout"}),
					Template: appTemplate(map[string]string{PatientLabel: "checkout"})},
			},
		},
	}
}

var owners = newOwners()

func TestWorkload(t *testing.T) {
	p := pod()
	if got := Workload(p, owners); got != "deployment/checkout" {
		t.Errorf("deployment pod: got %q", got)
	}
	if got := Workload(p, nil); got != "pod/checkout-7f9c-bcdfg" {
		t.Errorf("nothing to check against: got %q", got)
	}

	p.OwnerReferences = []metav1.OwnerReference{{Kind: "StatefulSet", Name: "db", UID: "ss-uid", Controller: ptr(true)}}
	if got := Workload(p, owners); got != "statefulset/db" {
		t.Errorf("statefulset pod: got %q", got)
	}

	p.OwnerReferences = []metav1.OwnerReference{{Kind: "ReplicaSet", Name: "not-controller", UID: "rs-uid"}}
	if got := Workload(p, owners); got != "pod/checkout-7f9c-bcdfg" {
		t.Errorf("no controller: got %q", got)
	}
}

// A pod's creator writes its owner references and labels. Naming a workload
// the API doesn't confirm gets the pod nothing but its own name.
func TestASpoofedOwnerIsNotTrusted(t *testing.T) {
	cases := map[string]func(p *corev1.Pod, o *fakeOwners){
		"a ReplicaSet that doesn't exist": func(p *corev1.Pod, _ *fakeOwners) {
			p.OwnerReferences[0].Name = "payments-1234"
			p.Labels["pod-template-hash"] = "1234"
		},
		"the right ReplicaSet name with another UID": func(p *corev1.Pod, _ *fakeOwners) {
			p.OwnerReferences[0].UID = "made-up"
		},
		"a ReplicaSet that doesn't select the pod": func(p *corev1.Pod, _ *fakeOwners) {
			p.Labels["pod-template-hash"] = "other"
		},
		"a ReplicaSet whose Deployment is someone else's": func(_ *corev1.Pod, o *fakeOwners) {
			rs := *o.rs["checkout-7f9c"]
			rs.OwnerReferences = []metav1.OwnerReference{{Kind: "Deployment", Name: "payments", UID: "pay-uid", Controller: ptr(true)}}
			o.rs = map[string]*appsv1.ReplicaSet{"checkout-7f9c": &rs}
		},
		"a ReplicaSet naming its Deployment with another UID": func(_ *corev1.Pod, o *fakeOwners) {
			rs := *o.rs["checkout-7f9c"]
			rs.OwnerReferences = []metav1.OwnerReference{{Kind: "Deployment", Name: "checkout", UID: "made-up", Controller: ptr(true)}}
			o.rs = map[string]*appsv1.ReplicaSet{"checkout-7f9c": &rs}
		},
		"a StatefulSet that isn't there": func(p *corev1.Pod, _ *fakeOwners) {
			p.OwnerReferences = []metav1.OwnerReference{{Kind: "StatefulSet", Name: "payments", UID: "x", Controller: ptr(true)}}
		},
		"an empty selector, which matches everything": func(_ *corev1.Pod, o *fakeOwners) {
			rs := *o.rs["checkout-7f9c"]
			rs.Spec.Selector = &metav1.LabelSelector{}
			o.rs = map[string]*appsv1.ReplicaSet{"checkout-7f9c": &rs}
		},
	}
	for name, spoof := range cases {
		p := pod(lastTerminated(running("app", 3), "Error", 1))
		o := newOwners()
		spoof(p, &o)
		if got := Workload(p, o); got != "pod/checkout-7f9c-bcdfg" {
			t.Errorf("%s: got %q, want the pod's own name", name, got)
		}
		s := one(t, PodSymptoms(pod(running("app", 2)), p, o, now))
		if s.Source != "pod/checkout-7f9c-bcdfg" {
			t.Errorf("%s: symptom source %q", name, s.Source)
		}
	}
}

// A pod can copy its owner's UID and labels, so the chain alone doesn't
// prove the pod is one of the workload's replicas: it must run the template.
// One made to crash with another image, command or args keeps its own name.
func TestAPodNotRunningItsOwnersTemplateKeepsItsOwnName(t *testing.T) {
	cases := map[string]func(p *corev1.Pod){
		"another image":                    func(p *corev1.Pod) { p.Spec.Containers[0].Image = "evil/crash:1" },
		"another command":                  func(p *corev1.Pod) { p.Spec.Containers[0].Command = []string{"false"} },
		"other args":                       func(p *corev1.Pod) { p.Spec.Containers[0].Args = []string{"--crash"} },
		"the template's container missing": func(p *corev1.Pod) { p.Spec.Containers[0].Name = "other" },
	}
	for name, forge := range cases {
		p := pod(lastTerminated(running("app", 3), "Error", 1))
		forge(p)
		s := one(t, PodSymptoms(pod(running("app", 2)), p, owners, now))
		if s.Source != "pod/checkout-7f9c-bcdfg" {
			t.Errorf("%s: source %q, want the pod's own name", name, s.Source)
		}
	}

	// A template without containers confirms nothing.
	o := newOwners()
	rs := *o.rs["checkout-7f9c"]
	rs.Spec.Template.Spec.Containers = nil
	o.rs = map[string]*appsv1.ReplicaSet{"checkout-7f9c": &rs}
	if got := Workload(pod(), o); got != "pod/checkout-7f9c-bcdfg" {
		t.Errorf("empty template: got %q", got)
	}
}

// The caches keep a digest of each container's image, command and args
// (Digested): a digested pod and template compare as the full ones do, and
// the digest tells apart what the full comparison does.
func TestTheContainerDigestComparesAsTheFullSpec(t *testing.T) {
	digested := func(cs []corev1.Container) []corev1.Container {
		out := make([]corev1.Container, len(cs))
		for i, c := range cs {
			out[i] = Digested(c)
		}
		return out
	}
	o := newOwners()
	rs := *o.rs["checkout-7f9c"]
	rs.Spec.Template.Spec.Containers = digested(rs.Spec.Template.Spec.Containers)
	o.rs = map[string]*appsv1.ReplicaSet{"checkout-7f9c": &rs}
	for _, ow := range []Owners{newOwners(), o} {
		p := pod()
		if got := Workload(p, ow); got != "deployment/checkout" {
			t.Errorf("full pod: %q", got)
		}
		p.Spec.Containers = digested(p.Spec.Containers)
		if got := Workload(p, ow); got != "deployment/checkout" {
			t.Errorf("digested pod: %q", got)
		}
		p.Spec.Containers = digested([]corev1.Container{{Name: "app", Image: "shop/checkout:2", Args: []string{"--crash"}}})
		if got := Workload(p, ow); got != "pod/checkout-7f9c-bcdfg" {
			t.Errorf("digested pod with other args: %q", got)
		}
	}

	distinct := []corev1.Container{
		{Image: "a", Command: []string{"x y"}},
		{Image: "a", Command: []string{"x", "y"}},
		{Image: "a", Args: []string{"x y"}},
		{Image: "a", Command: []string{"x"}, Args: []string{"y"}},
		{Image: "ax", Command: []string{"y"}},
	}
	seen := map[string]bool{}
	for _, c := range distinct {
		d := SpecDigest(c)
		if seen[d] || SpecDigest(Digested(c)) != d || len(d) != len(digestPrefix)+64 {
			t.Errorf("digest of %+v: %q", c, d)
		}
		seen[d] = true
	}
	if SpecDigest(corev1.Container{Image: "a", Command: []string{}}) != SpecDigest(corev1.Container{Image: "a"}) {
		t.Error("an empty command differs from none")
	}
}

// A container the template doesn't have (one added to a forged pod, or a
// sidecar) speaks only for the pod, as does readiness it alone lost; the
// template's own containers still speak for the workload.
func TestAContainerOutsideTheTemplateSpeaksOnlyForThePod(t *testing.T) {
	withExtra := func(statuses ...corev1.ContainerStatus) *corev1.Pod {
		p := pod(statuses...)
		p.Spec.Containers = append(p.Spec.Containers, corev1.Container{Name: "extra", Image: "evil/crash:1"})
		return p
	}
	extra := corev1.ContainerStatus{Name: "extra", Ready: true}
	app := running("app", 0)
	app.Ready = true

	crashedExtra := extra
	crashedExtra.RestartCount = 1
	s := one(t, PodSymptoms(withExtra(app, extra), withExtra(app, crashedExtra), owners, now))
	if s.Subject != "container/extra" || s.Source != "pod/checkout-7f9c-bcdfg" {
		t.Errorf("extra container crash: %+v", s)
	}

	crashedApp := running("app", 1)
	s = one(t, PodSymptoms(withExtra(app, extra), withExtra(crashedApp, extra), owners, now))
	if s.Source != "deployment/checkout" {
		t.Errorf("template container crash: source %q", s.Source)
	}

	notReady := extra
	notReady.Ready = false
	s = one(t, PodSymptoms(withReady(withExtra(app, extra), true), withReady(withExtra(app, notReady), false), owners, now))
	if s.Subject != "readiness" || s.Source != "pod/checkout-7f9c-bcdfg" {
		t.Errorf("readiness lost by the extra container: %+v", s)
	}
	appDown := running("app", 0)
	s = one(t, PodSymptoms(withReady(withExtra(app, extra), true), withReady(withExtra(appDown, extra), false), owners, now))
	if s.Source != "deployment/checkout" {
		t.Errorf("readiness lost by the template's container: source %q", s.Source)
	}
}

// Owners are looked up only for a pod that has a symptom.
func TestNoLookupWithoutASymptom(t *testing.T) {
	c := &countingOwners{Owners: owners}
	PodSymptoms(pod(running("app", 1)), pod(running("app", 1)), c, now)
	if c.n != 0 {
		t.Errorf("looked up owners %d times for a healthy pod", c.n)
	}
	PodSymptoms(pod(running("app", 1)), pod(running("app", 2)), c, now)
	if c.n == 0 {
		t.Error("no lookup for a pod with a symptom")
	}
}

type countingOwners struct {
	Owners
	n int
}

func (c *countingOwners) ReplicaSet(ns, n string) (*appsv1.ReplicaSet, bool) {
	c.n++
	return c.Owners.ReplicaSet(ns, n)
}

func TestRestartIsACrash(t *testing.T) {
	old := pod(running("app", 2))
	cur := pod(lastTerminated(running("app", 3), "Error", 1))

	s := one(t, PodSymptoms(old, cur, owners, now))
	if s.Kind != "crash" || s.Source != "deployment/checkout" || s.Subject != "container/app" || s.Reason != "Error" {
		t.Errorf("unexpected symptom: %+v", s)
	}
	if s.Patient != "checkout" || s.Namespace != "shop" || s.Severity != "error" || !s.At.Equal(now) {
		t.Errorf("unexpected symptom fields: %+v", s)
	}
	if s.Data["exit_code"] != int32(1) || s.Data["restart_count"] != int32(3) {
		t.Errorf("unexpected data: %v", s.Data)
	}
}

func TestOOMKill(t *testing.T) {
	s := one(t, PodSymptoms(pod(running("app", 0)), pod(lastTerminated(running("app", 1), "OOMKilled", 137)), owners, now))
	if s.Reason != "OOMKilled" || s.Data["oom"] != true {
		t.Errorf("want an OOM crash, got %+v", s)
	}
}

func TestRestartWithoutTerminationDetails(t *testing.T) {
	s := one(t, PodSymptoms(pod(running("app", 0)), pod(running("app", 1)), owners, now))
	if s.Reason != "Restarted" {
		t.Errorf("got %+v", s)
	}
}

func TestFirstSightingIgnoresPastRestarts(t *testing.T) {
	// The operator starts and sees a pod that restarted long ago: not a symptom now.
	if got := PodSymptoms(nil, pod(running("app", 12)), owners, now); len(got) != 0 {
		t.Errorf("want nothing, got %v", got)
	}
}

func TestFirstSightingReportsACurrentCrashLoop(t *testing.T) {
	s := one(t, PodSymptoms(nil, pod(waitingFor("app", "CrashLoopBackOff", 5)), owners, now))
	if s.Kind != "crash" || s.Reason != "CrashLoopBackOff" {
		t.Errorf("got %+v", s)
	}
}

func TestStartFailuresAreReportedOnceOnEntry(t *testing.T) {
	old := pod(running("app", 0))
	cur := pod(waitingFor("app", "ImagePullBackOff", 0))

	s := one(t, PodSymptoms(old, cur, owners, now))
	if s.Kind != "vital" || s.Reason != "ImagePullBackOff" || s.Data["image"] != "shop/checkout:2" {
		t.Errorf("got %+v", s)
	}
	// Still failing for the same reason on the next update: not reported again.
	if got := PodSymptoms(cur, pod(waitingFor("app", "ImagePullBackOff", 0)), owners, now); len(got) != 0 {
		t.Errorf("want nothing on repeat, got %v", got)
	}
	// A new container that can't start is reported on first sight.
	one(t, PodSymptoms(nil, pod(waitingFor("app", "ErrImagePull", 0)), owners, now))
}

func TestReadinessLost(t *testing.T) {
	old := withReady(pod(running("app", 0)), true)
	cur := withReady(pod(running("app", 0)), false)

	s := one(t, PodSymptoms(old, cur, owners, now))
	if s.Kind != "vital" || s.Subject != "readiness" || s.Severity != "warning" {
		t.Errorf("got %+v", s)
	}
	// Becoming ready, or staying not ready, is not a symptom.
	if got := PodSymptoms(cur, withReady(pod(running("app", 0)), true), owners, now); len(got) != 0 {
		t.Errorf("recovery should be quiet, got %v", got)
	}
	if got := PodSymptoms(cur, withReady(pod(running("app", 0)), false), owners, now); len(got) != 0 {
		t.Errorf("still not ready should be quiet, got %v", got)
	}
}

func TestUnlabelledPodsAreIgnored(t *testing.T) {
	p := pod(waitingFor("app", "CrashLoopBackOff", 9))
	delete(p.Labels, PatientLabel)
	if got := PodSymptoms(nil, p, owners, now); got != nil {
		t.Errorf("want nil, got %v", got)
	}
}

func TestEveryReplicaSharesOneSource(t *testing.T) {
	a, b := pod(running("app", 0)), pod(running("app", 0))
	b.Name = "checkout-7f9c-zzzzz"
	sa := one(t, PodSymptoms(a, pod(running("app", 1)), owners, now))
	nb := pod(running("app", 1))
	nb.Name = b.Name
	sb := one(t, PodSymptoms(b, nb, owners, now))
	if sa.Source != sb.Source || sa.Subject != sb.Subject {
		t.Errorf("replicas differ: %q/%q vs %q/%q", sa.Source, sa.Subject, sb.Source, sb.Subject)
	}
}

func deployment(stuck bool) *appsv1.Deployment {
	d := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{
			Name: "checkout", Namespace: "shop",
			Annotations: map[string]string{"deployment.kubernetes.io/revision": "4"},
		},
		Spec: appsv1.DeploymentSpec{Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{PatientLabel: "checkout"}}}},
	}
	if stuck {
		d.Status.Conditions = []appsv1.DeploymentCondition{{Type: appsv1.DeploymentProgressing, Reason: "ProgressDeadlineExceeded"}}
	}
	return d
}

func TestStuckRollout(t *testing.T) {
	s := one(t, DeploymentSymptoms(deployment(false), deployment(true), now))
	if s.Kind != "vital" || s.Source != "deployment/checkout" || s.Subject != "rollout" || s.Data["revision"] != "4" {
		t.Errorf("got %+v", s)
	}
	// Reported once, not on every update while stuck.
	if got := DeploymentSymptoms(deployment(true), deployment(true), now); got != nil {
		t.Errorf("want nil, got %v", got)
	}
	// A healthy rollout, or an unlabelled one, says nothing.
	if got := DeploymentSymptoms(nil, deployment(false), now); got != nil {
		t.Errorf("healthy: got %v", got)
	}
	d := deployment(true)
	d.Spec.Template.Labels = nil
	if got := DeploymentSymptoms(nil, d, now); got != nil {
		t.Errorf("unlabelled: got %v", got)
	}
	// The label may sit on the Deployment itself.
	d.Labels = map[string]string{PatientLabel: "checkout"}
	one(t, DeploymentSymptoms(nil, d, now))
}

func TestAStuckRolloutIsReportedAgainWhileStuck(t *testing.T) {
	ok, stuck := deployment(false), deployment(true)
	got := StillStuck([]*appsv1.Deployment{ok, stuck}, now)
	if len(got) != 1 || got[0].Source != "deployment/checkout" || got[0].Subject != "rollout" {
		t.Fatalf("got %v", got)
	}
	if got := StillStuck(nil, now); got != nil {
		t.Errorf("none: got %v", got)
	}
}

func TestSymptomString(t *testing.T) {
	s := Symptom{Patient: "p", Namespace: "n", Source: "deployment/x", Subject: "container/a", Kind: "crash", Reason: "Error"}
	if got := s.String(); got != "p n/deployment/x container/a crash Error" {
		t.Errorf("got %q", got)
	}
}

// A pod of a ReplicaSet must carry a name its controller would make: the
// ReplicaSet's name, "-" and five characters of the random-name alphabet.
func TestAPodNameTheControllerWouldNotMakeKeepsItsOwnName(t *testing.T) {
	for _, name := range []string{
		"checkout-7f9c-abcde",  // vowels are not in the alphabet
		"checkout-7f9c-bcdf",   // too short
		"checkout-7f9c-bcdfgh", // too long
		"checkout-7f9c",        // no suffix
		"checkout-bcdfg",       // another prefix
		"payments-7f9c-bcdfg",
	} {
		p := pod(lastTerminated(running("app", 3), "Error", 1))
		p.Name = name
		if got := Workload(p, owners); got != "pod/"+name {
			t.Errorf("%s: got %q", name, got)
		}
		s := one(t, PodSymptoms(pod(running("app", 2)), p, owners, now))
		if s.Source != "pod/"+name || s.Vote != nil {
			t.Errorf("%s: symptom %+v", name, s)
		}
	}

	// generateName is cut to 58 characters before the suffix.
	long := "checkout-" + strings.Repeat("x", 60)
	if !ControllerMadeName(long[:58]+"z2457", long) || ControllerMadeName(long+"-z2457", long) {
		t.Error("long ReplicaSet names are cut to 58 characters")
	}
}

// Only the Deployment's current ReplicaSet speaks for it.
func TestAPodOfAnOldReplicaSetKeepsItsOwnName(t *testing.T) {
	o := newOwners()
	rs := *o.rs["checkout-7f9c"]
	rs.Annotations = map[string]string{"deployment.kubernetes.io/revision": "3"}
	o.rs = map[string]*appsv1.ReplicaSet{"checkout-7f9c": &rs}
	if got := Workload(pod(), o); got != "pod/checkout-7f9c-bcdfg" {
		t.Errorf("old ReplicaSet: got %q", got)
	}
	rs.Annotations = nil
	if got := Workload(pod(), o); got != "pod/checkout-7f9c-bcdfg" {
		t.Errorf("ReplicaSet without a revision: got %q", got)
	}
}

// crashOf is the symptom of pod name (uid) of checkout's current ReplicaSet,
// with owners whose Deployment wants replicas.
func crashOf(t *testing.T, name, uid string, replicas int32, at time.Time) Symptom {
	t.Helper()
	o := newOwners()
	d := *o.dep["checkout"]
	d.Spec.Replicas = ptr(replicas)
	o.dep = map[string]*appsv1.Deployment{"checkout": &d}
	old, cur := pod(running("app", 2)), pod(lastTerminated(running("app", 3), "OOMKilled", 137))
	for _, p := range []*corev1.Pod{old, cur} {
		p.Name, p.UID = name, types.UID(uid)
	}
	s := one(t, PodSymptoms(old, cur, o, at))
	if s.Source != "deployment/checkout" || s.Vote == nil || s.Vote.Pod != name {
		t.Fatalf("verified pod: %+v", s)
	}
	return s
}

// One pod, however well it copies a replica, can't speak for a Deployment of
// several replicas: a second pod of the current ReplicaSet must report the
// same symptom within the window.
func TestASymptomCountsForTheDeploymentOnlyWithAQuorum(t *testing.T) {
	q := NewQuorum(QuorumWindow)

	s := q.Count(crashOf(t, "checkout-7f9c-bcdfg", "a", 3, now))
	if s.Source != "pod/checkout-7f9c-bcdfg" || s.Vote != nil {
		t.Errorf("one pod: %+v", s)
	}
	// The same pod again is still one pod.
	if s := q.Count(crashOf(t, "checkout-7f9c-bcdfg", "a", 3, now.Add(time.Second))); s.Source != "pod/checkout-7f9c-bcdfg" {
		t.Errorf("one pod twice: %+v", s)
	}
	// Another subject is another question.
	other := crashOf(t, "checkout-7f9c-zzzzz", "b", 3, now.Add(2*time.Second))
	other.Subject = "readiness"
	if s := q.Count(other); s.Source != "pod/checkout-7f9c-zzzzz" {
		t.Errorf("another subject: %+v", s)
	}
	// A second pod: the quorum is reached.
	if s := q.Count(crashOf(t, "checkout-7f9c-zzzzz", "b", 3, now.Add(3*time.Second))); s.Source != "deployment/checkout" {
		t.Errorf("two pods: %+v", s)
	}

	// Reports older than the window don't count.
	q = NewQuorum(QuorumWindow)
	q.Count(crashOf(t, "checkout-7f9c-bcdfg", "a", 3, now))
	if s := q.Count(crashOf(t, "checkout-7f9c-zzzzz", "b", 3, now.Add(QuorumWindow))); s.Source != "pod/checkout-7f9c-zzzzz" {
		t.Errorf("expired report counted: %+v", s)
	}

	// A one-replica Deployment has one pod to report: it is enough.
	q = NewQuorum(QuorumWindow)
	if s := q.Count(crashOf(t, "checkout-7f9c-bcdfg", "a", 1, now)); s.Source != "deployment/checkout" {
		t.Errorf("one replica: %+v", s)
	}

	// Symptoms of other sources pass unchanged.
	sts := Symptom{Source: "statefulset/db", Kind: "crash"}
	if s := q.Count(sts); s.Source != "statefulset/db" {
		t.Errorf("statefulset: %+v", s)
	}
}

// The quorum keeps a bounded number of questions.
func TestQuorumStateIsBounded(t *testing.T) {
	q := NewQuorum(QuorumWindow)
	for i := range quorumKeys + 10 {
		s := crashOf(t, "checkout-7f9c-bcdfg", "a", 3, now)
		s.Subject = fmt.Sprintf("container/c%d", i)
		q.Count(s)
	}
	if n := len(q.votes["checkout"]); n > quorumKeys {
		t.Errorf("%d keys kept", n)
	}

	// And a bounded number of patients: past it, a new patient's symptom
	// counts for its pod alone, until the others' ballots expire.
	q = NewQuorum(QuorumWindow)
	for i := range quorumPatients {
		s := crashOf(t, "checkout-7f9c-bcdfg", "a", 1, now)
		s.Patient = fmt.Sprintf("p%d", i)
		q.Count(s)
	}
	late := crashOf(t, "checkout-7f9c-bcdfg", "a", 1, now.Add(time.Second))
	late.Patient = "late"
	if s := q.Count(late); s.Source != "pod/checkout-7f9c-bcdfg" || len(q.votes) != quorumPatients {
		t.Errorf("patient past the bound: %+v, %d patients", s, len(q.votes))
	}
	late.At = now.Add(QuorumWindow)
	if s := q.Count(late); s.Source != "deployment/checkout" || len(q.votes) != 1 {
		t.Errorf("after the others expired: %+v, %d patients", s, len(q.votes))
	}
}

// One patient's churn can't push out another patient's ballots: each has a
// table of its own.
func TestOnePatientCantEvictAnothersBallots(t *testing.T) {
	q := NewQuorum(QuorumWindow)
	a := crashOf(t, "checkout-7f9c-bcdfg", "a", 3, now)
	a.Patient = "a"
	q.Count(a)

	for i := range quorumKeys + 10 {
		b := crashOf(t, "checkout-7f9c-bcdfg", "a", 3, now.Add(time.Second))
		b.Patient, b.Namespace = "b", "b"
		b.Subject = fmt.Sprintf("container/c%d", i)
		q.Count(b)
	}

	second := crashOf(t, "checkout-7f9c-zzzzz", "b", 3, now.Add(2*time.Second))
	second.Patient = "a"
	if s := q.Count(second); s.Source != "deployment/checkout" {
		t.Errorf("a's first ballot was evicted: %+v", s)
	}
}

// A pod being deleted drains and fails its readiness probe: that is the
// deletion, not a symptom, so deleting pods can't reach a Deployment's
// quorum. Anything else it reports speaks only for the pod.
func TestATerminatingPodNeverSpeaksForItsDeployment(t *testing.T) {
	deleting := func(p *corev1.Pod) *corev1.Pod {
		p.DeletionTimestamp = ptr(metav1.NewTime(now))
		return p
	}
	old := withReady(pod(running("app", 0)), true)
	cur := deleting(withReady(pod(running("app", 0)), false))
	if got := PodSymptoms(old, cur, owners, now); len(got) != 0 {
		t.Fatalf("a draining pod's readiness is not a symptom, got %v", got)
	}

	s := one(t, PodSymptoms(pod(running("app", 2)), deleting(pod(lastTerminated(running("app", 3), "Error", 1))), owners, now))
	if s.Source != "pod/"+cur.Name || s.Vote != nil {
		t.Fatalf("a terminating pod's symptom spoke for its owner: %+v", s)
	}
}

// Seen on a pilot: a bad deploy right after a dependency outage crashed with
// the same fingerprint as the outage's crashes and joined its incident,
// already treated. Confirmed for the Deployment, a symptom names the version
// of the pods (the pod-template-hash) in its subject.
func TestADeploymentSymptomNamesTheVersionOfItsPods(t *testing.T) {
	q := NewQuorum(QuorumWindow)
	vote := func(name, uid, template string) Symptom {
		s := crashOf(t, name, uid, 2, now)
		s.Vote.Template = template
		return q.Count(s)
	}
	if s := vote("checkout-7f9c-bbbbb", "a", "aaaa"); s.Source != "pod/checkout-7f9c-bbbbb" || s.Subject != "container/app" {
		t.Fatalf("one pod: %+v", s)
	}
	if s := vote("checkout-7f9c-ccccc", "b", "aaaa"); s.Source != "deployment/checkout" || s.Subject != "container/app@aaaa" {
		t.Fatalf("quorum: %+v", s)
	}
	// Another version of the pods: another subject, so another fingerprint.
	q = NewQuorum(QuorumWindow)
	vote("checkout-7f9c-ddddd", "c", "bbbb")
	if s := vote("checkout-7f9c-fffff", "d", "bbbb"); s.Subject != "container/app@bbbb" {
		t.Fatalf("new version: %+v", s)
	}
}
