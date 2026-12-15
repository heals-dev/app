package remedy

import (
	"context"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

func markGood(t *testing.T, cs *fake.Clientset, name string, good bool) {
	t.Helper()
	ctx := context.Background()
	rs, err := cs.AppsV1().ReplicaSets("shop").Get(ctx, name, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if good {
		rs.Annotations[KnownGoodAnnotation] = time.Now().UTC().Format(time.RFC3339)
	} else {
		delete(rs.Annotations, KnownGoodAnnotation)
	}
	if _, err := cs.AppsV1().ReplicaSets("shop").Update(ctx, rs, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
}

// Seen on a pilot (a Mongo outage): pods of a revision that had run stable
// crash-looped within an hour of a rollout, and the rollback went to the
// revision before, a broken one. A revision that ran stable is not rolled
// back from.
func TestRollbackRefusesWhenTheCurrentRevisionRanStable(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	markGood(t, cs, "checkout-b", true)
	_, err := Catalogue(cs, testPatients)["rollback_rollout"].Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err == nil || !strings.Contains(err.Error(), "ran stable") || !strings.Contains(err.Error(), "not rolled back") {
		t.Fatalf("want refused: the current revision ran stable, got %v", err)
	}
}

func TestRollbackNeedsARevisionKnownToWork(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	markGood(t, cs, "checkout-a", false)
	_, err := Catalogue(cs, testPatients)["rollback_rollout"].Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err == nil || !strings.Contains(err.Error(), "no earlier revision known to work") {
		t.Fatalf("want refused without a known-good revision, got %v", err)
	}
}

// Revision 3 is broken and revision 2 was broken too (rolled away from
// before it ran stable): the rollback skips 2 and returns to 1.
func TestRollbackSkipsARevisionThatNeverRanStable(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	d := get(t, cs, "checkout")
	d.Annotations[revisionAnnotation] = "3"
	d.Spec.Template = image("checkout:v3")
	if _, err := cs.AppsV1().Deployments("shop").Update(ctx, d, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	b, _ := cs.AppsV1().ReplicaSets("shop").Get(ctx, "checkout-b", metav1.GetOptions{})
	c := b.DeepCopy()
	c.Name, c.ResourceVersion, c.UID = "checkout-c", "", ""
	c.Annotations = map[string]string{revisionAnnotation: "3"}
	c.Spec.Template = image("checkout:v3")
	c.Spec.Template.Labels[appsv1.DefaultDeploymentUniqueLabelKey] = "checkout-c"
	c.Labels = c.Spec.Template.Labels
	c.CreationTimestamp = metav1.NewTime(time.Now().Add(-2 * time.Minute))
	if _, err := cs.AppsV1().ReplicaSets("shop").Create(ctx, c, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	r := Catalogue(cs, testPatients)["rollback_rollout"]
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	if img := get(t, cs, "checkout").Spec.Template.Spec.Containers[0].Image; img != "checkout:v1" {
		t.Fatalf("rolled back to %s, want checkout:v1 (v2 never ran stable)", img)
	}
}

// A deployment whose rollout completed, with its pods Ready since the given
// times, and its current ReplicaSet.
func stableCluster(readySince ...time.Time) *fake.Clientset {
	replicas := int32(len(readySince))
	tmpl := image("checkout:v1")
	d := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", UID: "d-1", Generation: 1,
			Labels: map[string]string{PatientLabel: "checkout"}, Annotations: map[string]string{revisionAnnotation: "1"}},
		Spec: appsv1.DeploymentSpec{Replicas: &replicas, Template: tmpl,
			Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}}},
		Status: appsv1.DeploymentStatus{ObservedGeneration: 1, Replicas: replicas, UpdatedReplicas: replicas, ReadyReplicas: replicas, AvailableReplicas: replicas},
	}
	rsTmpl := *tmpl.DeepCopy()
	rsTmpl.Labels[appsv1.DefaultDeploymentUniqueLabelKey] = "abc"
	rs := &appsv1.ReplicaSet{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-abc", Namespace: "shop", UID: "rs-1", Labels: rsTmpl.Labels,
			Annotations:     map[string]string{revisionAnnotation: "1"},
			OwnerReferences: []metav1.OwnerReference{*metav1.NewControllerRef(d, appsv1.SchemeGroupVersion.WithKind("Deployment"))}},
		Spec: appsv1.ReplicaSetSpec{Template: rsTmpl, Selector: &metav1.LabelSelector{MatchLabels: rsTmpl.Labels}},
	}
	objs := []any{d, rs}
	for i, at := range readySince {
		objs = append(objs, &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{Name: "checkout-abc-" + string(rune('a'+i)), Namespace: "shop", Labels: rsTmpl.Labels,
				OwnerReferences: []metav1.OwnerReference{*metav1.NewControllerRef(rs, appsv1.SchemeGroupVersion.WithKind("ReplicaSet"))}},
			Status: corev1.PodStatus{Conditions: []corev1.PodCondition{{Type: corev1.PodReady, Status: corev1.ConditionTrue, LastTransitionTime: metav1.NewTime(at)}}},
		})
	}
	cs := fake.NewClientset()
	for _, o := range objs {
		switch o := o.(type) {
		case *appsv1.Deployment:
			_, _ = cs.AppsV1().Deployments("shop").Create(context.Background(), o, metav1.CreateOptions{})
		case *appsv1.ReplicaSet:
			_, _ = cs.AppsV1().ReplicaSets("shop").Create(context.Background(), o, metav1.CreateOptions{})
		case *corev1.Pod:
			_, _ = cs.CoreV1().Pods("shop").Create(context.Background(), o, metav1.CreateOptions{})
		}
	}
	return cs
}

func TestKnownGoodMarksOnlyARevisionThatRanStable(t *testing.T) {
	ctx, now := context.Background(), time.Now()
	k := func(cs *fake.Clientset) KnownGood { return KnownGood{CS: cs, Namespaces: []string{"shop"}} }
	marked := func(cs *fake.Clientset) string {
		rs, _ := cs.AppsV1().ReplicaSets("shop").Get(ctx, "checkout-abc", metav1.GetOptions{})
		return rs.Annotations[KnownGoodAnnotation]
	}

	// Both pods Ready for ten minutes: marked, once.
	cs := stableCluster(now.Add(-10*time.Minute), now.Add(-6*time.Minute))
	if n := k(cs).Mark(ctx, now); n != 1 || marked(cs) == "" {
		t.Fatalf("a stable revision: marked %d, annotation %q", n, marked(cs))
	}
	if n := k(cs).Mark(ctx, now); n != 0 {
		t.Fatalf("marked again: %d", n)
	}

	// One pod Ready for only a minute (it restarted): not yet.
	cs = stableCluster(now.Add(-10*time.Minute), now.Add(-time.Minute))
	if n := k(cs).Mark(ctx, now); n != 0 || marked(cs) != "" {
		t.Fatalf("a pod Ready for a minute: marked %d", n)
	}

	// A rollout not complete (a pod not ready): not marked.
	cs = stableCluster(now.Add(-10*time.Minute), now.Add(-10*time.Minute))
	d, _ := cs.AppsV1().Deployments("shop").Get(ctx, "checkout", metav1.GetOptions{})
	d.Status.ReadyReplicas = 1
	_, _ = cs.AppsV1().Deployments("shop").UpdateStatus(ctx, d, metav1.UpdateOptions{})
	if n := k(cs).Mark(ctx, now); n != 0 {
		t.Fatalf("an incomplete rollout: marked %d", n)
	}
}
