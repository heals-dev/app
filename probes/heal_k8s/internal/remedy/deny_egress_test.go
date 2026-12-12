package remedy

import (
	"context"
	"strings"
	"testing"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	networkingv1 "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

func denier(cs *fake.Clientset, keep ...networkingv1.NetworkPolicyEgressRule) Remedy {
	return Catalogue(cs, testPatients, WithIsolation(Isolation{Enforced: true, KeepEgress: keep}))["deny_egress"]
}

func denyPolicy(t *testing.T, cs *fake.Clientset) networkingv1.NetworkPolicy {
	t.Helper()
	var found []networkingv1.NetworkPolicy
	for name, p := range policies(t, cs, "shop") {
		if strings.HasPrefix(name, denyEgressPrefix) {
			found = append(found, p)
		}
	}
	if len(found) != 1 {
		t.Fatalf("want exactly one deny_egress policy, got %d", len(found))
	}
	return found[0]
}

func TestDenyEgressDescriptor(t *testing.T) {
	d := denier(fake.NewClientset()).Describe()
	if d.GetName() != "deny_egress" || d.GetLevel() != 3 || d.GetReversibility() != healsv1.Reversibility_REVERSIBILITY_REVERSIBLE {
		t.Fatalf("descriptor: %v", d)
	}
}

// deny_egress governs egress alone: ingress is left as it is, DNS is kept
// only when asked, and the operator's kept egress stays. Its undo deletes
// only its own policy.
func TestDenyEgressGovernsEgressOnlyAndUndoes(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	keep, err := ParseKeepEgress("10.96.0.20/32:7443")
	if err != nil {
		t.Fatal(err)
	}
	r := denier(cs, keep...)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	p := denyPolicy(t, cs)
	if len(p.Spec.PolicyTypes) != 1 || p.Spec.PolicyTypes[0] != networkingv1.PolicyTypeEgress || len(p.Spec.Ingress) != 0 {
		t.Fatalf("policy types %v, ingress %v", p.Spec.PolicyTypes, p.Spec.Ingress)
	}
	// No DNS: only the kept egress.
	if len(p.Spec.Egress) != 1 || p.Spec.Egress[0].To[0].IPBlock.CIDR != "10.96.0.20/32" {
		t.Fatalf("egress: %+v", p.Spec.Egress)
	}
	if p.Spec.PodSelector.MatchLabels[PatientLabel] != "checkout" || p.Annotations[IsolatesAnnotation] != "deployment/checkout" {
		t.Fatalf("selector %v, annotations %v", p.Spec.PodSelector, p.Annotations)
	}
	if err := r.Rollback(ctx, undo); err != nil {
		t.Fatal(err)
	}
	if _, left := policies(t, cs, "shop")[p.Name]; left {
		t.Fatal("the policy survived its undo")
	}
	if _, theirs := policies(t, cs, "shop")["default-deny"]; !theirs {
		t.Fatal("a policy heals didn't make was deleted")
	}

	// DNS when asked.
	target, err = r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-7d9f-abcde", "dns": true})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	p = denyPolicy(t, cs)
	if len(p.Spec.Egress) != 2 || p.Spec.Egress[0].Ports[0].Port.IntValue() != 53 {
		t.Fatalf("egress with dns: %+v", p.Spec.Egress)
	}
	pod, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-7d9f-abcde", metav1.GetOptions{})
	if id := pod.Labels[IsolationLabel]; id == "" || p.Spec.PodSelector.MatchLabels[IsolationLabel] != id {
		t.Fatalf("pod labels %v, selector %v", pod.Labels, p.Spec.PodSelector)
	}
}

// Ingress is not deny_egress's to allow; and a workload denied egress, or
// isolated, is not made a second heals policy (whose allow rules would open
// what the first one closes), in either order.
func TestDenyEgressRefusals(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	r := denier(cs)
	if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout",
		"allow_ingress": []any{map[string]any{"namespace": "orders"}}}); err == nil || !strings.Contains(err.Error(), "allow_ingress") {
		t.Fatalf("allow_ingress: want a refusal, got %v", err)
	}
	if _, err := Catalogue(cs, testPatients)["deny_egress"].Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil ||
		!strings.Contains(err.Error(), "--networkpolicy-enforced") {
		t.Fatalf("without enforcement: want a refusal, got %v", err)
	}
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"deny_egress", "isolate_workload"} {
		other := Catalogue(cs, testPatients, WithIsolation(Isolation{Enforced: true}))[name]
		if _, err := other.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil || !strings.Contains(err.Error(), "already isolated") {
			t.Errorf("%s after deny_egress: want a refusal, got %v", name, err)
		}
	}
	// A deployment denied egress is not rolled back either.
	d, err := cs.AppsV1().Deployments("shop").Get(ctx, "checkout", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if err := notIsolated(ctx, cs, d); err == nil {
		t.Error("rollback of a deployment denied egress: want a refusal")
	}
}

// Another policy that allows the workload's egress would keep it open, and
// is named; one that allows only its ingress doesn't matter to deny_egress.
func TestDenyEgressLooksOnlyAtEgressAllows(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	ingressOnly := &networkingv1.NetworkPolicy{
		ObjectMeta: metav1.ObjectMeta{Name: "from-orders", Namespace: "shop"},
		Spec: networkingv1.NetworkPolicySpec{
			PodSelector: metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}},
			PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeIngress},
			Ingress:     []networkingv1.NetworkPolicyIngressRule{{}},
		},
	}
	if _, err := cs.NetworkingV1().NetworkPolicies("shop").Create(ctx, ingressOnly, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	r := denier(cs)
	if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err != nil {
		t.Fatalf("an ingress-only allow: %v", err)
	}
	// isolate_workload, which cuts ingress too, is refused by it.
	iso := isolator(cs, testPatients)
	if _, err := iso.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil || !strings.Contains(err.Error(), "from-orders") {
		t.Fatalf("isolate with an ingress allow: want a refusal, got %v", err)
	}
	egress := ingressOnly.DeepCopy()
	egress.Name, egress.ResourceVersion = "to-world", ""
	egress.Spec.PolicyTypes = []networkingv1.PolicyType{networkingv1.PolicyTypeEgress}
	egress.Spec.Ingress, egress.Spec.Egress = nil, []networkingv1.NetworkPolicyEgressRule{{}}
	if _, err := cs.NetworkingV1().NetworkPolicies("shop").Create(ctx, egress, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil || !strings.Contains(err.Error(), "to-world") {
		t.Fatalf("an egress allow: want a refusal naming it, got %v", err)
	}
}
