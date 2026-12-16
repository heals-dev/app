package remedy

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
)

// testPatients: checkout and payments both live in namespace shop.
var testPatients = patients.Set{"checkout": {"shop"}, "payments": {"shop"}}

func image(img string) corev1.PodTemplateSpec {
	return corev1.PodTemplateSpec{
		ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{"app": "checkout"}},
		Spec:       corev1.PodSpec{Containers: []corev1.Container{{Name: "app", Image: img}}},
	}
}

// cluster: deployment checkout (patient checkout) at revision 2 running v2,
// with its revision-1 ReplicaSet running v1, known good; and payments, another patient.
func cluster() *fake.Clientset {
	replicas := int32(2)
	d := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{
			Name: "checkout", Namespace: "shop", UID: types.UID("d-1"),
			Labels:      map[string]string{PatientLabel: "checkout"},
			Annotations: map[string]string{revisionAnnotation: "2"},
		},
		Spec: appsv1.DeploymentSpec{
			Replicas: &replicas, Template: image("checkout:v2"),
			Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}},
		},
	}
	owner := []metav1.OwnerReference{*metav1.NewControllerRef(d, appsv1.SchemeGroupVersion.WithKind("Deployment"))}
	rs := func(name, rev, img string, made time.Time) *appsv1.ReplicaSet {
		t := image(img)
		t.Labels[appsv1.DefaultDeploymentUniqueLabelKey] = name
		ann := map[string]string{revisionAnnotation: rev}
		// Revision 1 ran stable before revision 2 was rolled out.
		if rev == "1" {
			ann[KnownGoodAnnotation] = made.Add(time.Hour).UTC().Format(time.RFC3339)
		}
		return &appsv1.ReplicaSet{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "shop", OwnerReferences: owner, Labels: t.Labels, Annotations: ann, CreationTimestamp: metav1.NewTime(made)},
			Spec:       appsv1.ReplicaSetSpec{Template: t},
		}
	}
	other := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "payments", Namespace: "shop", Labels: map[string]string{PatientLabel: "payments"}},
		Spec:       appsv1.DeploymentSpec{Template: image("payments:v1")},
	}
	// Revision 2 was rolled out ten minutes ago.
	now := time.Now()
	return fake.NewClientset(d, rs("checkout-a", "1", "checkout:v1", now.Add(-48*time.Hour)), rs("checkout-b", "2", "checkout:v2", now.Add(-10*time.Minute)), other)
}

func get(t *testing.T, cs *fake.Clientset, name string) *appsv1.Deployment {
	t.Helper()
	d, err := cs.AppsV1().Deployments("shop").Get(context.Background(), name, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func TestCatalogueAndDescriptors(t *testing.T) {
	c := Catalogue(fake.NewClientset(), testPatients)
	var names []string
	for _, d := range Descriptors(c) {
		names = append(names, d.GetName())
		// Only the read-only capture is level 0.
		if (d.GetLevel() == 0) != (d.GetName() == "capture_evidence") || d.GetDescription() == "" {
			t.Errorf("%s: incomplete descriptor", d.GetName())
		}
	}
	if strings.Join(names, ",") != "capture_evidence,deny_egress,isolate_workload,quarantine_pod,restart_rollout,revert_configmap,rollback_rollout,scale,set_flag" {
		t.Fatalf("catalogue: %v", names)
	}
}

func TestRollbackRolloutAndItsUndo(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	r := Catalogue(cs, testPatients)["rollback_rollout"]

	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	d := get(t, cs, "checkout")
	if img := d.Spec.Template.Spec.Containers[0].Image; img != "checkout:v1" {
		t.Fatalf("after rollback image is %s, want checkout:v1", img)
	}
	if _, has := d.Spec.Template.Labels[appsv1.DefaultDeploymentUniqueLabelKey]; has {
		t.Error("the ReplicaSet hash label must not be copied into the deployment")
	}
	if err := r.Rollback(ctx, undo); err != nil {
		t.Fatal(err)
	}
	if img := get(t, cs, "checkout").Spec.Template.Spec.Containers[0].Image; img != "checkout:v2" {
		t.Fatalf("after undo image is %s, want checkout:v2", img)
	}
}

func TestTargetsMustBelongToThePatient(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	for _, r := range Catalogue(cs, testPatients) {
		params := map[string]any{"workload": "deployment/payments", "replicas": float64(1)}
		if _, err := r.Validate(ctx, "checkout", params); err == nil {
			t.Errorf("%s: a treatment for checkout reached payments", r.Describe().GetName())
		}
	}
	for _, w := range []any{"pod/checkout", "deployment/", nil, "deployment/missing"} {
		if _, err := Catalogue(cs, testPatients)["restart_rollout"].Validate(ctx, "checkout", map[string]any{"workload": w}); err == nil {
			t.Errorf("workload %v: want an error", w)
		}
	}
}

func TestRollbackListsOnlyTheDeploymentsReplicaSetsBounded(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	var lists []metav1.ListOptions
	cs.PrependReactor("list", "replicasets", func(a k8stesting.Action) (bool, runtime.Object, error) {
		lists = append(lists, a.(k8stesting.ListActionImpl).GetListOptions())
		return false, nil, nil
	})
	r := Catalogue(cs, testPatients)["rollback_rollout"]
	params := map[string]any{"workload": "deployment/checkout"}
	if _, err := r.Validate(ctx, "checkout", params); err != nil {
		t.Fatal(err)
	}
	if len(lists) != 1 || lists[0].LabelSelector != "app=checkout" || lists[0].Limit != maxReplicaSets {
		t.Fatalf("ReplicaSet lists: %+v", lists)
	}

	// More than the bound: refused, not guessed from a partial list.
	cs.PrependReactor("list", "replicasets", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, &appsv1.ReplicaSetList{ListMeta: metav1.ListMeta{Continue: "more"}}, nil
	})
	if _, err := r.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), "more than") {
		t.Fatalf("a truncated list must be refused, got %v", err)
	}
}

func TestRollbackNeedsASelector(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	d := get(t, cs, "checkout")
	d.Spec.Selector = nil
	if _, err := cs.AppsV1().Deployments("shop").Update(ctx, d, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	_, err := Catalogue(cs, testPatients)["rollback_rollout"].Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err == nil || !strings.Contains(err.Error(), "selector") {
		t.Fatalf("a deployment without a selector must be refused, got %v", err)
	}
}

func TestRollbackNeedsAPreviousRevision(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	_ = cs.AppsV1().ReplicaSets("shop").Delete(ctx, "checkout-a", metav1.DeleteOptions{})
	if _, err := Catalogue(cs, testPatients)["rollback_rollout"].Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil {
		t.Fatal("want an error without a previous revision")
	}
}

func TestScaleBoundsAndUndo(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	s := Catalogue(cs, testPatients)["scale"]
	for _, bad := range []any{float64(-1), float64(51), 2.5, "3", nil} {
		if _, err := s.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout", "replicas": bad}); err == nil {
			t.Errorf("replicas %v: want an error", bad)
		}
	}
	target, err := s.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout", "replicas": float64(5)})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := s.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	if n := *get(t, cs, "checkout").Spec.Replicas; n != 5 {
		t.Fatalf("replicas %d, want 5", n)
	}
	if err := s.Rollback(ctx, undo); err != nil {
		t.Fatal(err)
	}
	if n := *get(t, cs, "checkout").Spec.Replicas; n != 2 {
		t.Fatalf("after undo replicas %d, want 2", n)
	}
}

func TestRestartIsForwardOnly(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	r := Catalogue(cs, testPatients)["restart_rollout"]
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout", "namespace": "shop"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	if get(t, cs, "checkout").Spec.Template.Annotations["heals.dev/restartedAt"] == "" {
		t.Fatal("restart annotation not set")
	}
	if err := r.Rollback(ctx, nil); !errors.Is(err, ErrForwardOnly) {
		t.Fatalf("rollback: %v", err)
	}
}

// A workload labelled for a patient in a namespace that is not the patient's
// is never a target: the label alone proves nothing (anyone who can create a
// deployment in any namespace can set it).
func TestTargetsOnlyInThePatientsNamespaces(t *testing.T) {
	ctx := context.Background()
	forged := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{
		Name: "checkout", Namespace: "evil", Labels: map[string]string{PatientLabel: "checkout"},
	}, Spec: appsv1.DeploymentSpec{Template: image("evil:v1")}}
	cs := fake.NewClientset(forged)
	for _, r := range Catalogue(cs, testPatients) {
		for _, params := range []map[string]any{
			{"workload": "deployment/checkout", "replicas": float64(1), "configmap": "checkout"},
			{"workload": "deployment/checkout", "replicas": float64(1), "configmap": "checkout", "namespace": "evil"},
			{"workload": "deployment/checkout", "replicas": float64(1), "configmap": "checkout", "namespace": 7},
		} {
			if _, err := r.Validate(ctx, "checkout", params); err == nil {
				t.Errorf("%s %v: reached a workload outside the patient's namespaces", r.Describe().GetName(), params)
			}
		}
	}
	// An unconfigured patient gets nothing, whatever its labels.
	if _, err := Catalogue(cluster(), patients.Set{"payments": {"shop"}})["scale"].Validate(ctx, "checkout",
		map[string]any{"workload": "deployment/checkout", "replicas": float64(3)}); err == nil {
		t.Error("an unconfigured patient must be refused")
	}
}

// A patient that spans namespaces must name one, and only one of its own.
func TestAPatientInSeveralNamespacesNamesOne(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	ps := patients.Set{"checkout": {"shop", "shop-eu"}}
	s := Catalogue(cs, ps)["scale"]
	params := map[string]any{"workload": "deployment/checkout", "replicas": float64(3)}
	if _, err := s.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), "params.namespace") {
		t.Fatalf("want a params.namespace error, got %v", err)
	}
	params["namespace"] = "shop"
	target, err := s.Validate(ctx, "checkout", params)
	if err != nil {
		t.Fatal(err)
	}
	if target.Namespace != "shop" {
		t.Fatalf("namespace %q", target.Namespace)
	}
}

// rollback_rollout fixes a crash loop after a deploy, so only after a recent
// one: a deployment that has run its revision for longer is not rolled back.
func TestRollbackNeedsARecentRollout(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	r := Catalogue(cs, testPatients)["rollback_rollout"]
	params := map[string]any{"workload": "deployment/checkout"}

	rs, _ := cs.AppsV1().ReplicaSets("shop").Get(ctx, "checkout-b", metav1.GetOptions{})
	rs.CreationTimestamp = metav1.NewTime(time.Now().Add(-2 * time.Hour))
	if _, err := cs.AppsV1().ReplicaSets("shop").Update(ctx, rs, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), "no rollout within") {
		t.Fatalf("a long-stable deployment must not be rolled back, got %v", err)
	}
	// The runbook may widen the window, within a bound.
	params["rollout_within_minutes"] = float64(180)
	if _, err := r.Validate(ctx, "checkout", params); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []any{float64(0), float64(1441), 2.5, "60"} {
		params["rollout_within_minutes"] = bad
		if _, err := r.Validate(ctx, "checkout", params); err == nil {
			t.Errorf("rollout_within_minutes %v: want an error", bad)
		}
	}
}

// A template deployed before, deployed again, takes up its old ReplicaSet
// (made back then, now with a revision-history): that rollout is when it was
// taken up, from the deployment's Progressing condition once it completed
// and from its oldest pod while it hasn't.
func TestRollbackJudgesAReusedReplicaSetByItsNewRollout(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	r := Catalogue(cs, testPatients)["rollback_rollout"]
	params := map[string]any{"workload": "deployment/checkout"}
	rsets := cs.AppsV1().ReplicaSets("shop")

	// checkout-b (revision 2) was made five hours ago for revision 1... and
	// is current again; checkout-a holds the revision before.
	b, _ := rsets.Get(ctx, "checkout-b", metav1.GetOptions{})
	b.CreationTimestamp = metav1.NewTime(time.Now().Add(-5 * time.Hour))
	b.Annotations[historyAnnotation] = "1"
	b.Spec.Selector = &metav1.LabelSelector{MatchLabels: b.Labels}
	if _, err := rsets.Update(ctx, b, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	pod := func(name string, made time.Time, owner *appsv1.ReplicaSet) {
		p := &corev1.Pod{ObjectMeta: metav1.ObjectMeta{
			Name: name, Namespace: "shop", Labels: owner.Labels, CreationTimestamp: metav1.NewTime(made),
			OwnerReferences: []metav1.OwnerReference{*metav1.NewControllerRef(owner, appsv1.SchemeGroupVersion.WithKind("ReplicaSet"))},
		}}
		if _, err := cs.CoreV1().Pods("shop").Create(ctx, p, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	// No pod yet: only the ReplicaSet's age is known, and that is old.
	if _, err := r.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), "no rollout within") {
		t.Fatalf("want refused without a pod of the rollout, got %v", err)
	}
	// Crash-looping pods made five minutes ago: a rollout now.
	pod("checkout-b-1", time.Now().Add(-5*time.Minute), b)
	pod("checkout-b-2", time.Now().Add(-4*time.Minute), b)
	if _, err := r.Validate(ctx, "checkout", params); err != nil {
		t.Fatalf("a bad template deployed again must be rolled back: %v", err)
	}

	// Once that rollout completed, its time is the condition's, whatever
	// pods are made since: here it completed two hours ago.
	d := get(t, cs, "checkout")
	d.Status.Conditions = []appsv1.DeploymentCondition{{
		Type: appsv1.DeploymentProgressing, Status: corev1.ConditionTrue, Reason: "NewReplicaSetAvailable",
		Message: `ReplicaSet "checkout-b" has successfully progressed.`, LastUpdateTime: metav1.NewTime(time.Now().Add(-2 * time.Hour)),
	}}
	if _, err := cs.AppsV1().Deployments("shop").UpdateStatus(ctx, d, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), "no rollout within") {
		t.Fatalf("a revision that completed long ago must not be rolled back for its new pods, got %v", err)
	}
	// Completed ten minutes ago: recent.
	d = get(t, cs, "checkout")
	d.Status.Conditions[0].LastUpdateTime = metav1.NewTime(time.Now().Add(-10 * time.Minute))
	if _, err := cs.AppsV1().Deployments("shop").UpdateStatus(ctx, d, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Validate(ctx, "checkout", params); err != nil {
		t.Fatal(err)
	}
	// While the reused ReplicaSet rolls out, the controller leaves the
	// condition naming the one before (as seen on k3s 1.37): its rollout
	// hasn't completed, so its pods tell. Here they are five minutes old.
	d = get(t, cs, "checkout")
	d.Status.Conditions[0].Message = `ReplicaSet "checkout-a" has successfully progressed.`
	d.Status.Conditions[0].LastUpdateTime = metav1.NewTime(time.Now().Add(-3 * time.Hour))
	if _, err := cs.AppsV1().Deployments("shop").UpdateStatus(ctx, d, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Validate(ctx, "checkout", params); err != nil {
		t.Fatalf("a reused ReplicaSet still rolling out must be judged by its pods: %v", err)
	}
}

// replace deletes the checkout deployment and makes another under the same
// name and label, with a new UID.
func replace(t *testing.T, cs *fake.Clientset) {
	t.Helper()
	ctx := context.Background()
	d := get(t, cs, "checkout")
	if err := cs.AppsV1().Deployments("shop").Delete(ctx, "checkout", metav1.DeleteOptions{}); err != nil {
		t.Fatal(err)
	}
	d.UID, d.ResourceVersion = types.UID("d-2"), ""
	if _, err := cs.AppsV1().Deployments("shop").Create(ctx, d, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
}

func unlabel(t *testing.T, cs *fake.Clientset) {
	t.Helper()
	d := get(t, cs, "checkout")
	delete(d.Labels, PatientLabel)
	if _, err := cs.AppsV1().Deployments("shop").Update(context.Background(), d, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
}

// Apply reads the deployment again by name: one replaced or relabelled
// since Validate is refused, and left as it is.
func TestApplyRefusesADeploymentReplacedOrRelabelledSinceValidation(t *testing.T) {
	ctx := context.Background()
	params := map[string]any{"workload": "deployment/checkout", "replicas": float64(5)}
	for _, name := range []string{"rollback_rollout", "scale", "restart_rollout"} {
		for change, do := range map[string]func(*testing.T, *fake.Clientset){"replaced": replace, "unlabelled": unlabel} {
			cs := cluster()
			r := Catalogue(cs, testPatients)[name]
			target, err := r.Validate(ctx, "checkout", params)
			if err != nil {
				t.Fatal(err)
			}
			do(t, cs)
			before := get(t, cs, "checkout")
			if _, err := r.Apply(ctx, target); err == nil || !strings.Contains(err.Error(), "not the one validated") {
				t.Errorf("%s on a %s deployment: %v", name, change, err)
			}
			if after := get(t, cs, "checkout"); *after.Spec.Replicas != *before.Spec.Replicas || after.Spec.Template.Spec.Containers[0].Image != before.Spec.Template.Spec.Containers[0].Image || after.Spec.Template.Annotations["heals.dev/restartedAt"] != "" {
				t.Errorf("%s changed a %s deployment", name, change)
			}
		}
	}
}

// Rollback, up to a day later, refuses a deployment replaced since, and one
// whose changed field someone changed again: their change stays.
func TestRollbackRefusesAReplacedOrChangedDeployment(t *testing.T) {
	ctx := context.Background()
	cases := []struct {
		remedy string
		params map[string]any
		change func(*appsv1.Deployment)
	}{
		{"scale", map[string]any{"workload": "deployment/checkout", "replicas": float64(5)}, func(d *appsv1.Deployment) { n := int32(7); d.Spec.Replicas = &n }},
		{"rollback_rollout", map[string]any{"workload": "deployment/checkout"}, func(d *appsv1.Deployment) { d.Spec.Template.Spec.Containers[0].Image = "checkout:v3" }},
	}
	for _, c := range cases {
		for _, how := range []string{"replaced", "changed"} {
			cs := cluster()
			r := Catalogue(cs, testPatients)[c.remedy]
			target, err := r.Validate(ctx, "checkout", c.params)
			if err != nil {
				t.Fatal(err)
			}
			undo, err := r.Apply(ctx, target)
			if err != nil {
				t.Fatal(err)
			}
			if how == "replaced" {
				replace(t, cs)
			} else {
				d := get(t, cs, "checkout")
				c.change(d)
				if _, err := cs.AppsV1().Deployments("shop").Update(ctx, d, metav1.UpdateOptions{}); err != nil {
					t.Fatal(err)
				}
			}
			before := get(t, cs, "checkout")
			if err := r.Rollback(ctx, undo); err == nil {
				t.Errorf("%s: the undo ran on a %s deployment", c.remedy, how)
			}
			after := get(t, cs, "checkout")
			if *after.Spec.Replicas != *before.Spec.Replicas || after.Spec.Template.Spec.Containers[0].Image != before.Spec.Template.Spec.Containers[0].Image {
				t.Errorf("%s: a refused undo changed the deployment", c.remedy)
			}
		}
	}
}

// A deployment is found with one Get by name, never a list of everything
// labelled for the patient.
func TestTargetsAreReadByNameNotListed(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	cs.PrependReactor("list", "deployments", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("listed")
	})
	params := map[string]any{"workload": "deployment/checkout", "replicas": float64(3)}
	for _, name := range []string{"rollback_rollout", "scale", "restart_rollout"} {
		if _, err := Catalogue(cs, testPatients)[name].Validate(ctx, "checkout", params); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// A deployment, or the revision it runs, marked heals.dev/no-rollback is
// never rolled back: a crash a client can provoke must not bring back the
// revision a security fix replaced.
func TestRollbackRefusesARevisionMarkedNoRollback(t *testing.T) {
	ctx := context.Background()
	for _, onTemplate := range []bool{false, true} {
		cs := cluster()
		d := get(t, cs, "checkout")
		if onTemplate {
			d.Spec.Template.Annotations = map[string]string{NoRollbackAnnotation: "true"}
		} else {
			d.Annotations[NoRollbackAnnotation] = "true"
		}
		if _, err := cs.AppsV1().Deployments("shop").Update(ctx, d, metav1.UpdateOptions{}); err != nil {
			t.Fatal(err)
		}
		r := Catalogue(cs, testPatients)["rollback_rollout"]
		if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil || !strings.Contains(err.Error(), NoRollbackAnnotation) {
			t.Errorf("on template %v: want a refusal naming the annotation, got %v", onTemplate, err)
		}
	}
}

// A template the owner already wrote to the spec but that is not rolled out
// yet (paused, not yet seen by the controller, or not the current
// ReplicaSet's) is never replaced by an older revision.
func TestRollbackRefusesATemplateNotRolledOutYet(t *testing.T) {
	ctx := context.Background()
	cases := map[string]func(d *appsv1.Deployment){
		"paused":   func(d *appsv1.Deployment) { d.Spec.Paused = true },
		"unsynced": func(d *appsv1.Deployment) { d.Generation, d.Status.ObservedGeneration = 3, 2 },
		"pending":  func(d *appsv1.Deployment) { d.Spec.Template.Spec.Containers[0].Image = "checkout:v3" },
	}
	for name, change := range cases {
		cs := cluster()
		d := get(t, cs, "checkout")
		change(d)
		if _, err := cs.AppsV1().Deployments("shop").Update(ctx, d, metav1.UpdateOptions{}); err != nil {
			t.Fatal(err)
		}
		r := Catalogue(cs, testPatients)["rollback_rollout"]
		if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil || !strings.Contains(err.Error(), "not rolled back") {
			t.Errorf("%s: want a refusal, got %v", name, err)
		}
		target := Target{Patient: "checkout", Namespace: "shop", Name: "checkout", UID: d.UID, Params: map[string]any{"window": DefaultRolloutWindow}}
		if _, err := r.Apply(ctx, target); err == nil {
			t.Errorf("%s: Apply rolled back", name)
		}
		if img := get(t, cs, "checkout").Spec.Template.Spec.Containers[0].Image; img == "checkout:v1" {
			t.Errorf("%s: the pending template was replaced", name)
		}
	}
}

// A rollback, or its undo, never puts back a template whose pods an
// isolation of the deployment would not hold: without the patient label the
// current pods carry, or on the host network. Otherwise an isolated workload
// would be back on the network while the isolation is recorded as in place.
func TestRollbackNeverLeavesAnIsolationsPods(t *testing.T) {
	ctx := context.Background()
	setTemplate := func(t *testing.T, cs *fake.Clientset, rs string, f func(*corev1.PodTemplateSpec)) {
		t.Helper()
		set, err := cs.AppsV1().ReplicaSets("shop").Get(ctx, rs, metav1.GetOptions{})
		if err != nil {
			t.Fatal(err)
		}
		f(&set.Spec.Template)
		if _, err := cs.AppsV1().ReplicaSets("shop").Update(ctx, set, metav1.UpdateOptions{}); err != nil {
			t.Fatal(err)
		}
		if rs == "checkout-b" {
			d := get(t, cs, "checkout")
			f(&d.Spec.Template)
			if _, err := cs.AppsV1().Deployments("shop").Update(ctx, d, metav1.UpdateOptions{}); err != nil {
				t.Fatal(err)
			}
		}
	}
	label := func(p *corev1.PodTemplateSpec) { p.Labels[PatientLabel] = "checkout" }
	params := map[string]any{"workload": "deployment/checkout"}

	// The current pods are labelled; the previous revision's aren't.
	cs := cluster()
	setTemplate(t, cs, "checkout-b", label)
	r := Catalogue(cs, testPatients)["rollback_rollout"]
	if _, err := r.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), PatientLabel) {
		t.Errorf("unlabelled previous revision: want a refusal, got %v", err)
	}

	// Labelled, but on the host network.
	setTemplate(t, cs, "checkout-a", label)
	setTemplate(t, cs, "checkout-a", func(p *corev1.PodTemplateSpec) { p.Spec.HostNetwork = true })
	if _, err := r.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), "host network") {
		t.Errorf("host-network previous revision: want a refusal, got %v", err)
	}

	// Labelled and off the host network: rolled back.
	setTemplate(t, cs, "checkout-a", func(p *corev1.PodTemplateSpec) { p.Spec.HostNetwork = false })
	if _, err := r.Validate(ctx, "checkout", params); err != nil {
		t.Errorf("isolable previous revision: %v", err)
	}

	// Unlabelled current pods roll back to labelled ones; the undo would
	// take the label away again, so it is refused.
	cs = cluster()
	setTemplate(t, cs, "checkout-a", label)
	r = Catalogue(cs, testPatients)["rollback_rollout"]
	target, err := r.Validate(ctx, "checkout", params)
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	if err := r.Rollback(ctx, undo); err == nil || !strings.Contains(err.Error(), PatientLabel) {
		t.Errorf("undo to unlabelled pods: want a refusal, got %v", err)
	}
	if img := get(t, cs, "checkout").Spec.Template.Spec.Containers[0].Image; img != "checkout:v1" {
		t.Errorf("after a refused undo image is %s, want checkout:v1", img)
	}
}

// A deployment isolated now is not rolled back, nor is a rollback undone
// while it is: the template put back may carry pod labels that another
// policy in the namespace opens, and policies add up, so the isolation would
// end while still recorded as in place.
func TestRollbackRefusesAnIsolatedDeployment(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	r := Catalogue(cs, testPatients)["rollback_rollout"]
	params := map[string]any{"workload": "deployment/checkout"}
	target, err := r.Validate(ctx, "checkout", params)
	if err != nil {
		t.Fatal(err)
	}
	isolate := func(t *testing.T) {
		t.Helper()
		policy := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{
			Name: isolationPrefix + "x", Namespace: "shop",
			// Of another patient's label: any isolation of the deployment counts.
			Labels:      map[string]string{ManagedByLabel: managedBy, PatientLabel: "payments"},
			Annotations: map[string]string{IsolatesAnnotation: "deployment/checkout"},
		}}
		if _, err := cs.NetworkingV1().NetworkPolicies("shop").Create(ctx, policy, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	unisolate := func(t *testing.T) {
		t.Helper()
		if err := cs.NetworkingV1().NetworkPolicies("shop").Delete(ctx, isolationPrefix+"x", metav1.DeleteOptions{}); err != nil {
			t.Fatal(err)
		}
	}

	isolate(t)
	if _, err := r.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), "isolated") {
		t.Errorf("validate while isolated: want a refusal, got %v", err)
	}
	if _, err := r.Apply(ctx, target); err == nil || !strings.Contains(err.Error(), "isolated") {
		t.Errorf("apply while isolated: want a refusal, got %v", err)
	}
	if img := get(t, cs, "checkout").Spec.Template.Spec.Containers[0].Image; img != "checkout:v2" {
		t.Fatalf("an isolated deployment was rolled back to %s", img)
	}

	unisolate(t)
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	isolate(t)
	if err := r.Rollback(ctx, undo); err == nil || !strings.Contains(err.Error(), "isolated") {
		t.Errorf("undo while isolated: want a refusal, got %v", err)
	}
	if img := get(t, cs, "checkout").Spec.Template.Spec.Containers[0].Image; img != "checkout:v1" {
		t.Errorf("an isolated deployment's rollback was undone to %s", img)
	}
	unisolate(t)
	if err := r.Rollback(ctx, undo); err != nil {
		t.Errorf("undo once the isolation is gone: %v", err)
	}
}

func TestSmokeNoopIsOptInAndDoesNothing(t *testing.T) {
	if _, ok := Catalogue(fake.NewClientset(), testPatients)["smoke_noop"]; ok {
		t.Fatal("smoke_noop offered without WithSmoke")
	}
	cs := cluster()
	r, ok := Catalogue(cs, testPatients, WithSmoke(true, nil))["smoke_noop"]
	if !ok {
		t.Fatal("WithSmoke(true): no smoke_noop")
	}
	d := r.Describe()
	if d.GetLevel() != 0 || d.GetReversibility() != healsv1.Reversibility_REVERSIBILITY_REVERSIBLE ||
		d.GetDomain() != healsv1.Domain_DOMAIN_OPS || d.GetBlastRadius() != healsv1.BlastRadius_BLAST_RADIUS_PROCESS {
		t.Fatalf("descriptor: %v", d)
	}
	ctx := context.Background()
	if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil {
		t.Fatal("params accepted")
	}
	if _, err := r.Validate(ctx, "billing", nil); err == nil {
		t.Fatal("an unconfigured patient accepted")
	}
	tgt, err := r.Validate(ctx, "checkout", map[string]any{})
	if err != nil {
		t.Fatal(err)
	}
	before := cs.Actions()
	undo, err := r.Apply(ctx, tgt)
	if err != nil {
		t.Fatal(err)
	}
	if err := r.Rollback(ctx, undo); err != nil {
		t.Fatal(err)
	}
	if err := r.Rollback(ctx, "something else"); err == nil {
		t.Fatal("a foreign undo accepted")
	}
	if len(cs.Actions()) != len(before) {
		t.Fatalf("smoke_noop called the API: %v", cs.Actions()[len(before):])
	}
}
