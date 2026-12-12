package remedy

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
)

// quarantineCluster: in shop, checkout's ReplicaSet (selector app and
// pod-template-hash), its pod, and a Service selecting tier=web, which the
// pod carries; payments' pod. In evil, a pod labelled checkout.
func quarantineCluster(objs ...runtime.Object) *fake.Clientset {
	yes := true
	rs := &appsv1.ReplicaSet{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-7d9f", Namespace: "shop", UID: "rs-1"},
		Spec: appsv1.ReplicaSetSpec{Selector: &metav1.LabelSelector{MatchLabels: map[string]string{
			"app": "checkout", "pod-template-hash": "7d9f"}}},
	}
	pod := func(ns, name, patient string) *corev1.Pod {
		return &corev1.Pod{ObjectMeta: metav1.ObjectMeta{
			Name: name, Namespace: ns, UID: types.UID("p-" + ns + "-" + name),
			Labels:          map[string]string{"app": "checkout", "pod-template-hash": "7d9f", "tier": "web", "version": "v2", PatientLabel: patient},
			OwnerReferences: []metav1.OwnerReference{{APIVersion: "apps/v1", Kind: "ReplicaSet", Name: "checkout-7d9f", UID: "rs-1", Controller: &yes}},
		}}
	}
	svc := &corev1.Service{ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop"},
		Spec: corev1.ServiceSpec{Selector: map[string]string{"tier": "web"}}}
	other := &corev1.Service{ObjectMeta: metav1.ObjectMeta{Name: "payments", Namespace: "shop"},
		Spec: corev1.ServiceSpec{Selector: map[string]string{"app": "payments"}}}
	all := append([]runtime.Object{rs, pod("shop", "checkout-1", "checkout"), pod("shop", "payments-1", "payments"),
		pod("evil", "checkout-x", "checkout"), svc, other}, objs...)
	return fake.NewClientset(all...)
}

func quarantiner(cs *fake.Clientset) Remedy { return Catalogue(cs, testPatients)["quarantine_pod"] }

func TestQuarantineDescriptorIsForwardOnly(t *testing.T) {
	d := quarantiner(fake.NewClientset()).Describe()
	if d.GetLevel() != 3 || d.GetReversibility() != healsv1.Reversibility_REVERSIBILITY_FORWARD_ONLY {
		t.Fatalf("descriptor: %v", d)
	}
	if err := quarantiner(fake.NewClientset()).Rollback(context.Background(), nil); !errors.Is(err, ErrForwardOnly) {
		t.Fatalf("rollback: %v", err)
	}
}

// The labels the ReplicaSet and the Service select it by come off, and only
// those; the patient label stays, the pod gets the quarantine label, and the
// labels taken off are recorded on it and in the result's note.
func TestQuarantineTakesThePodOutOfItsServiceAndReplicaSet(t *testing.T) {
	ctx, cs := context.Background(), quarantineCluster()
	r := quarantiner(cs)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-1"})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	p, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-1", metav1.GetOptions{})
	for _, gone := range []string{"app", "pod-template-hash", "tier"} {
		if _, has := p.Labels[gone]; has {
			t.Errorf("label %s is still on the pod: %v", gone, p.Labels)
		}
	}
	if p.Labels["version"] != "v2" || p.Labels[PatientLabel] != "checkout" || p.Labels[QuarantineLabel] == "" {
		t.Errorf("labels kept: %v", p.Labels)
	}
	var recorded map[string]string
	if err := json.Unmarshal([]byte(p.Annotations[QuarantinedLabelsAnnotation]), &recorded); err != nil ||
		recorded["app"] != "checkout" || recorded["pod-template-hash"] != "7d9f" || recorded["tier"] != "web" || len(recorded) != 3 {
		t.Errorf("recorded labels: %v (%v)", p.Annotations, err)
	}
	note := undo.(Explained).Note()
	if !strings.Contains(note, `"tier":"web"`) || !strings.Contains(note, "shop/checkout-1") {
		t.Errorf("note: %s", note)
	}
	// Quarantined once only.
	if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-1"}); err == nil || !strings.Contains(err.Error(), "already") {
		t.Errorf("second quarantine: want a refusal, got %v", err)
	}
}

// An existing annotation map gets the record added, not replaced.
func TestQuarantineKeepsThePodsAnnotations(t *testing.T) {
	ctx, cs := context.Background(), quarantineCluster()
	p, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-1", metav1.GetOptions{})
	p.Annotations = map[string]string{"team": "shop"}
	if _, err := cs.CoreV1().Pods("shop").Update(ctx, p, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	r := quarantiner(cs)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-1"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	p, _ = cs.CoreV1().Pods("shop").Get(ctx, "checkout-1", metav1.GetOptions{})
	if p.Annotations["team"] != "shop" || p.Annotations[QuarantinedLabelsAnnotation] == "" {
		t.Fatalf("annotations: %v", p.Annotations)
	}
}

func TestQuarantineRefusals(t *testing.T) {
	ctx := context.Background()
	yes := true
	refused := func(t *testing.T, cs *fake.Clientset, params map[string]any, want string) {
		t.Helper()
		if _, err := quarantiner(cs).Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%v: want a refusal with %q, got %v", params, want, err)
		}
	}
	pod := map[string]any{"workload": "pod/checkout-1"}

	cs := quarantineCluster()
	refused(t, cs, map[string]any{"workload": "deployment/checkout"}, "pod/<name>")
	refused(t, cs, map[string]any{"workload": "pod/payments-1"}, "no pod")
	refused(t, cs, map[string]any{"workload": "pod/checkout-x", "namespace": "evil"}, "evil")
	refused(t, cs, map[string]any{"workload": "pod/nope"}, "no pod")

	// A StatefulSet's pod.
	cs = quarantineCluster()
	p, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-1", metav1.GetOptions{})
	p.OwnerReferences = []metav1.OwnerReference{{APIVersion: "apps/v1", Kind: "StatefulSet", Name: "db", UID: "ss", Controller: &yes}}
	_, _ = cs.CoreV1().Pods("shop").Update(ctx, p, metav1.UpdateOptions{})
	refused(t, cs, pod, "StatefulSet")

	// A ReplicaSet of that name that isn't the controller.
	cs = quarantineCluster()
	p, _ = cs.CoreV1().Pods("shop").Get(ctx, "checkout-1", metav1.GetOptions{})
	p.OwnerReferences[0].UID = "rs-other"
	_, _ = cs.CoreV1().Pods("shop").Update(ctx, p, metav1.UpdateOptions{})
	refused(t, cs, pod, "not its controller")

	// A ReplicaSet that selects by expressions.
	cs = quarantineCluster()
	rs, _ := cs.AppsV1().ReplicaSets("shop").Get(ctx, "checkout-7d9f", metav1.GetOptions{})
	rs.Spec.Selector.MatchExpressions = []metav1.LabelSelectorRequirement{{Key: "app", Operator: metav1.LabelSelectorOpExists}}
	_, _ = cs.AppsV1().ReplicaSets("shop").Update(ctx, rs, metav1.UpdateOptions{})
	refused(t, cs, pod, "match expressions")

	// Selected by the patient label: quarantine keeps it.
	cs = quarantineCluster(&corev1.Service{ObjectMeta: metav1.ObjectMeta{Name: "by-patient", Namespace: "shop"},
		Spec: corev1.ServiceSpec{Selector: map[string]string{PatientLabel: "checkout"}}})
	refused(t, cs, pod, PatientLabel)

	// Nothing selects it: a bare pod no Service selects.
	cs = fake.NewClientset(&corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "checkout-1", Namespace: "shop", UID: "p", Labels: map[string]string{PatientLabel: "checkout"}}})
	refused(t, cs, pod, "nothing to take it out of")

	// Being deleted.
	now := metav1.Now()
	cs = fake.NewClientset(&corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "checkout-1", Namespace: "shop", UID: "p", DeletionTimestamp: &now,
		Finalizers: []string{"x"}, Labels: map[string]string{PatientLabel: "checkout", "tier": "web"}}})
	refused(t, cs, pod, "being deleted")

	// Too many services to tell.
	cs = quarantineCluster()
	cs.PrependReactor("list", "services", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, &corev1.ServiceList{ListMeta: metav1.ListMeta{Continue: "more"}}, nil
	})
	refused(t, cs, pod, "more than")
}

// The labels quarantine takes off must not let the pod out of a
// NetworkPolicy's hold, nor bring it under a new one: policies add up, so
// either may open what is closed now. A pod isolated on its own (by the
// heals.dev/isolation label, which stays) is quarantined.
func TestQuarantineKeepsThePodHeldByItsPolicies(t *testing.T) {
	ctx := context.Background()
	byApp := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: "checkout-egress", Namespace: "shop"},
		Spec: networkingv1.NetworkPolicySpec{
			PodSelector: metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}},
			PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeEgress},
		}}
	cs := quarantineCluster(byApp)
	r := quarantiner(cs)
	if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-1"}); err == nil || !strings.Contains(err.Error(), "checkout-egress") {
		t.Fatalf("leaving a policy's hold: want a refusal naming it, got %v", err)
	}

	// Still held in that direction by another policy that keeps selecting
	// it: allowed (it only loses allow rules).
	byVersion := byApp.DeepCopy()
	byVersion.Name, byVersion.Spec.PodSelector.MatchLabels = "by-version", map[string]string{"version": "v2"}
	if _, err := cs.NetworkingV1().NetworkPolicies("shop").Create(ctx, byVersion, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-1"}); err != nil {
		t.Fatalf("still held: %v", err)
	}

	// A policy for pods without tier would select it after.
	cs = quarantineCluster(&networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: "untiered", Namespace: "shop"},
		Spec: networkingv1.NetworkPolicySpec{PodSelector: metav1.LabelSelector{MatchExpressions: []metav1.LabelSelectorRequirement{
			{Key: "tier", Operator: metav1.LabelSelectorOpDoesNotExist}}}}})
	if _, err := quarantiner(cs).Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-1"}); err == nil || !strings.Contains(err.Error(), "untiered") {
		t.Fatalf("joining a policy: want a refusal naming it, got %v", err)
	}

	// Isolated on its own first: the isolation's selector stays true.
	cs = quarantineCluster()
	iso := Catalogue(cs, testPatients, WithIsolation(Isolation{Enforced: true}))["isolate_workload"]
	target, err := iso.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-1"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := iso.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	r = quarantiner(cs)
	target, err = r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-1"})
	if err != nil {
		t.Fatalf("an isolated pod: %v", err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	p, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-1", metav1.GetOptions{})
	if p.Labels[IsolationLabel] == "" {
		t.Fatalf("the isolation label came off: %v", p.Labels)
	}
}

// Apply reads the pod again: replaced, relabelled, or with other labels to
// take off than validated (a Service came since), nothing is changed.
func TestQuarantineApplyRechecks(t *testing.T) {
	ctx := context.Background()
	params := map[string]any{"workload": "pod/checkout-1"}

	cs := quarantineCluster()
	r := quarantiner(cs)
	target, err := r.Validate(ctx, "checkout", params)
	if err != nil {
		t.Fatal(err)
	}
	p, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-1", metav1.GetOptions{})
	p.Labels[PatientLabel] = "payments"
	_, _ = cs.CoreV1().Pods("shop").Update(ctx, p, metav1.UpdateOptions{})
	if _, err := r.Apply(ctx, target); err == nil || !strings.Contains(err.Error(), "not the one validated") {
		t.Fatalf("relabelled: want a refusal, got %v", err)
	}

	cs = quarantineCluster()
	r = quarantiner(cs)
	if target, err = r.Validate(ctx, "checkout", params); err != nil {
		t.Fatal(err)
	}
	extra := &corev1.Service{ObjectMeta: metav1.ObjectMeta{Name: "v2", Namespace: "shop"}, Spec: corev1.ServiceSpec{Selector: map[string]string{"version": "v2"}}}
	_, _ = cs.CoreV1().Services("shop").Create(ctx, extra, metav1.CreateOptions{})
	if _, err := r.Apply(ctx, target); err == nil || !strings.Contains(err.Error(), "changed since validation") {
		t.Fatalf("a new service: want a refusal, got %v", err)
	}
	p, _ = cs.CoreV1().Pods("shop").Get(ctx, "checkout-1", metav1.GetOptions{})
	if p.Labels["app"] != "checkout" || p.Labels[QuarantineLabel] != "" {
		t.Fatalf("changed anyway: %v", p.Labels)
	}

	// A patch the API server refuses changes nothing and is reported.
	cs = quarantineCluster()
	r = quarantiner(cs)
	if target, err = r.Validate(ctx, "checkout", params); err != nil {
		t.Fatal(err)
	}
	cs.PrependReactor("patch", "pods", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("conflict")
	})
	if _, err := r.Apply(ctx, target); err == nil || !strings.Contains(err.Error(), "conflict") {
		t.Fatalf("refused patch: %v", err)
	}
}
