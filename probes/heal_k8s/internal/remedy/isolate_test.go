package remedy

import (
	"context"
	"errors"
	"fmt"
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

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

// netCluster: in shop, deployment checkout and its pod (patient checkout), a
// payments pod and deployment, and a policy heals didn't make. In evil, a pod
// and a deployment labelled checkout. Created objects get UIDs, as from the
// API server.
func netCluster() *fake.Clientset {
	podLabels := func(patient, app string) map[string]string {
		return map[string]string{"app": app, PatientLabel: patient}
	}
	dep := func(ns, name, patient string) *appsv1.Deployment {
		return &appsv1.Deployment{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns, UID: types.UID("d-" + ns + "-" + name), Labels: map[string]string{PatientLabel: patient}},
			Spec: appsv1.DeploymentSpec{
				Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": name}},
				Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: podLabels(patient, name)}},
			},
		}
	}
	pod := func(ns, name, patient, app string) *corev1.Pod {
		return &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns, UID: types.UID("p-" + ns + "-" + name), Labels: podLabels(patient, app)}}
	}
	theirs := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: "default-deny", Namespace: "shop", UID: "theirs"}}
	cs := fake.NewClientset(
		dep("shop", "checkout", "checkout"), pod("shop", "checkout-7d9f-abcde", "checkout", "checkout"),
		dep("shop", "payments", "payments"), pod("shop", "payments-1", "payments", "payments"),
		dep("evil", "checkout", "checkout"), pod("evil", "checkout-x", "checkout", "checkout"),
		theirs,
	)
	n := 0
	cs.PrependReactor("create", "networkpolicies", func(a k8stesting.Action) (bool, runtime.Object, error) {
		n++
		a.(k8stesting.CreateAction).GetObject().(*networkingv1.NetworkPolicy).UID = types.UID(fmt.Sprintf("np-%d", n))
		return false, nil, nil
	})
	return cs
}

func isolator(cs *fake.Clientset, ps patients.Set, keep ...networkingv1.NetworkPolicyEgressRule) Remedy {
	return Catalogue(cs, ps, WithIsolation(Isolation{Enforced: true, KeepEgress: keep}))["isolate_workload"]
}

func policies(t *testing.T, cs *fake.Clientset, ns string) map[string]networkingv1.NetworkPolicy {
	t.Helper()
	list, err := cs.NetworkingV1().NetworkPolicies(ns).List(context.Background(), metav1.ListOptions{})
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]networkingv1.NetworkPolicy{}
	for _, p := range list.Items {
		out[p.Name] = p
	}
	return out
}

func ours(t *testing.T, cs *fake.Clientset) networkingv1.NetworkPolicy {
	t.Helper()
	var found []networkingv1.NetworkPolicy
	for name, p := range policies(t, cs, "shop") {
		if strings.HasPrefix(name, isolationPrefix) {
			found = append(found, p)
		}
	}
	if len(found) != 1 {
		t.Fatalf("want exactly one heals policy, got %d", len(found))
	}
	return found[0]
}

func TestIsolateDescriptorNeedsApproval(t *testing.T) {
	d := isolator(fake.NewClientset(), testPatients).Describe()
	if d.GetLevel() != 3 || d.GetReversibility() != healsv1.Reversibility_REVERSIBILITY_REVERSIBLE ||
		d.GetBlastRadius() != healsv1.BlastRadius_BLAST_RADIUS_APPLICATION || d.GetDomain() != healsv1.Domain_DOMAIN_INFRA {
		t.Fatalf("descriptor: %v", d)
	}
}

// heal-k8s can't tell whether the network plugin enforces NetworkPolicy, so
// without --networkpolicy-enforced nothing is isolated.
func TestIsolateRefusedUnlessEnforcementIsDeclared(t *testing.T) {
	cs := netCluster()
	r := Catalogue(cs, testPatients)["isolate_workload"]
	_, err := r.Validate(context.Background(), "checkout", map[string]any{"workload": "deployment/checkout"})
	if err == nil || !strings.Contains(err.Error(), "--networkpolicy-enforced") {
		t.Fatalf("want a refusal naming the flag, got %v", err)
	}
	if len(policies(t, cs, "shop")) != 1 {
		t.Fatal("a policy was made")
	}
}

func TestIsolateDeploymentThenRollbackOnlyItsPolicy(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	r := isolator(cs, testPatients)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	p := ours(t, cs)
	if got := p.Spec.PodSelector.MatchLabels; len(got) != 2 || got["app"] != "checkout" || got[PatientLabel] != "checkout" {
		t.Errorf("selector %v: want the deployment's selector plus the patient label", got)
	}
	if len(p.Spec.PolicyTypes) != 2 || len(p.Spec.Ingress) != 0 {
		t.Errorf("want all ingress denied and both directions governed: %+v", p.Spec)
	}
	if len(p.Spec.Egress) != 1 || p.Spec.Egress[0].To[0].NamespaceSelector.MatchLabels[corev1.LabelMetadataName] != "kube-system" {
		t.Errorf("want DNS as the only egress: %+v", p.Spec.Egress)
	}
	if p.Annotations[IsolatesAnnotation] != "deployment/checkout" || p.Labels[ManagedByLabel] != "heal-k8s" || p.Labels[PatientLabel] != "checkout" {
		t.Errorf("metadata: %v %v", p.Labels, p.Annotations)
	}
	if len(p.OwnerReferences) != 1 || p.OwnerReferences[0].UID != "d-shop-checkout" {
		t.Errorf("owner: %+v", p.OwnerReferences)
	}

	if err := r.Rollback(ctx, undo); err != nil {
		t.Fatal(err)
	}
	left := policies(t, cs, "shop")
	if len(left) != 1 || left["default-deny"].UID != "theirs" {
		t.Fatalf("after rollback: %v", left)
	}
	// A second rollback finds nothing of its own and touches nothing.
	if err := r.Rollback(ctx, undo); err == nil || !strings.Contains(err.Error(), "already gone") {
		t.Fatalf("second rollback: %v", err)
	}
	if len(policies(t, cs, "shop")) != 1 {
		t.Fatal("the second rollback deleted something")
	}
}

func TestIsolatePodLabelsItThenUnlabels(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	r := isolator(cs, testPatients)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-7d9f-abcde"})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	p := ours(t, cs)
	id := p.Annotations[IsolationIDAnnotation]
	pod, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-7d9f-abcde", metav1.GetOptions{})
	if id == "" || pod.Labels[IsolationLabel] != id {
		t.Fatalf("pod labels %v, policy id %q", pod.Labels, id)
	}
	if sel := p.Spec.PodSelector.MatchLabels; len(sel) != 2 || sel[IsolationLabel] != id || sel[PatientLabel] != "checkout" {
		t.Fatalf("selector %v", sel)
	}
	if p.OwnerReferences[0].Kind != "Pod" || p.OwnerReferences[0].UID != pod.UID {
		t.Errorf("owner %+v", p.OwnerReferences)
	}
	// Other pods are untouched.
	other, _ := cs.CoreV1().Pods("shop").Get(ctx, "payments-1", metav1.GetOptions{})
	if _, has := other.Labels[IsolationLabel]; has {
		t.Fatal("another pod was labelled")
	}

	if err := r.Rollback(ctx, undo); err != nil {
		t.Fatal(err)
	}
	pod, _ = cs.CoreV1().Pods("shop").Get(ctx, "checkout-7d9f-abcde", metav1.GetOptions{})
	if _, has := pod.Labels[IsolationLabel]; has || pod.Labels[PatientLabel] != "checkout" {
		t.Fatalf("after rollback pod labels %v", pod.Labels)
	}
	if len(policies(t, cs, "shop")) != 1 {
		t.Fatal("rollback left its policy or took another")
	}
}

// If the pod can't be labelled, the policy made for it is deleted again.
func TestIsolatePodLeavesNothingWhenLabellingFails(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	cs.PrependReactor("patch", "pods", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("conflict")
	})
	r := isolator(cs, testPatients)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-7d9f-abcde"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err == nil {
		t.Fatal("want an error")
	}
	if len(policies(t, cs, "shop")) != 1 {
		t.Fatal("the policy outlived the failed apply")
	}
}

// Rollback deletes only the policy it made: one by the same name with another
// UID or id, or not managed by heal-k8s, is left alone.
func TestIsolateRollbackNeverDeletesAPolicyItDidntMake(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	r := isolator(cs, testPatients)
	target, _ := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	p := ours(t, cs)
	// Someone deleted it and made another by the same name.
	_ = cs.NetworkingV1().NetworkPolicies("shop").Delete(ctx, p.Name, metav1.DeleteOptions{})
	replacement := p.DeepCopy()
	replacement.ResourceVersion = ""
	if _, err := cs.NetworkingV1().NetworkPolicies("shop").Create(ctx, replacement, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	if err := r.Rollback(ctx, undo); err == nil || !strings.Contains(err.Error(), "not the one") {
		t.Fatalf("want a refusal, got %v", err)
	}
	if len(policies(t, cs, "shop")) != 2 {
		t.Fatal("a policy it didn't make was deleted")
	}

	// A forged undo for someone else's policy is refused too.
	forged := isolationUndo{namespace: "shop", policy: "default-deny", policyUID: "theirs"}
	if err := r.Rollback(ctx, forged); err == nil {
		t.Fatal("deleted a policy heal-k8s didn't make")
	}
	if _, ok := policies(t, cs, "shop")["default-deny"]; !ok {
		t.Fatal("default-deny was deleted")
	}
	if err := r.Rollback(ctx, "not an undo"); err == nil {
		t.Fatal("want an error for a foreign undo value")
	}
}

func TestIsolateOnlyThePatientsWorkloadsInItsNamespaces(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	r := isolator(cs, testPatients)
	for _, params := range []map[string]any{
		{"workload": "deployment/payments"},
		{"workload": "pod/payments-1"},
		{"workload": "deployment/checkout", "namespace": "evil"},
		{"workload": "pod/checkout-x", "namespace": "evil"},
		{"workload": "pod/checkout-x"},
		{"workload": "deployment/checkout", "namespace": 7},
		{"workload": "deployment/missing"},
		{"workload": "pod/missing"},
		{"workload": "statefulset/checkout"},
		{"workload": "deployment/"},
		{"workload": "checkout"},
		{"workload": nil},
		{},
	} {
		if _, err := r.Validate(ctx, "checkout", params); err == nil {
			t.Errorf("%v: want a refusal", params)
		}
	}
	if _, err := isolator(cs, patients.Set{"payments": {"shop"}}).Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil {
		t.Error("an unconfigured patient must be refused")
	}
	if len(policies(t, cs, "shop")) != 1 || len(policies(t, cs, "evil")) != 0 {
		t.Fatal("validation made a policy")
	}
}

func TestIsolateRefusesWhatAPolicyCantIsolate(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	r := isolator(cs, testPatients)
	params := map[string]any{"workload": "deployment/checkout"}
	d, _ := cs.AppsV1().Deployments("shop").Get(ctx, "checkout", metav1.GetOptions{})

	noLabel := d.DeepCopy()
	delete(noLabel.Spec.Template.Labels, PatientLabel)
	hostNet := d.DeepCopy()
	hostNet.Spec.Template.Spec.HostNetwork = true
	noSelector := d.DeepCopy()
	noSelector.Spec.Selector = &metav1.LabelSelector{}
	otherPatient := d.DeepCopy()
	otherPatient.Spec.Selector.MatchLabels[PatientLabel] = "payments"
	for name, bad := range map[string]*appsv1.Deployment{"no patient label": noLabel, "host network": hostNet, "empty selector": noSelector, "other patient": otherPatient} {
		if _, err := cs.AppsV1().Deployments("shop").Update(ctx, bad, metav1.UpdateOptions{}); err != nil {
			t.Fatal(err)
		}
		if _, err := r.Validate(ctx, "checkout", params); err == nil {
			t.Errorf("%s: want a refusal", name)
		}
	}
}

// A pod of the deployment that hasn't finished must be one the policy
// isolates: on the host network, or without the patient label (an older
// revision's, left by an unfinished rollout), it would keep its network
// while the deployment is reported isolated. Validate and Apply refuse it.
func TestIsolateDeploymentRefusesRunningPodsThePolicyMisses(t *testing.T) {
	ctx := context.Background()
	params := map[string]any{"workload": "deployment/checkout"}
	old := func(mutate func(*corev1.Pod)) *corev1.Pod {
		p := &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "checkout-old", Namespace: "shop", UID: "p-old", Labels: map[string]string{"app": "checkout", PatientLabel: "checkout"}}}
		mutate(p)
		return p
	}
	for name, tc := range map[string]struct {
		pod  *corev1.Pod
		want string
	}{
		"host network":     {old(func(p *corev1.Pod) { p.Spec.HostNetwork = true }), "host network"},
		"no patient label": {old(func(p *corev1.Pod) { delete(p.Labels, PatientLabel) }), "isn't labelled"},
		"other patient":    {old(func(p *corev1.Pod) { p.Labels[PatientLabel] = "payments" }), "isn't labelled"},
	} {
		cs := netCluster()
		r := isolator(cs, testPatients)
		target, err := r.Validate(ctx, "checkout", params)
		if err != nil {
			t.Fatal(err)
		}
		// Appears after validation: Apply's own check refuses it.
		if _, err := cs.CoreV1().Pods("shop").Create(ctx, tc.pod, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
		if _, err := r.Apply(ctx, target); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: apply: want a refusal (%s), got %v", name, tc.want, err)
		}
		if _, err := r.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: validate: want a refusal (%s), got %v", name, tc.want, err)
		}
		if len(policies(t, cs, "shop")) != 1 {
			t.Errorf("%s: a policy was made", name)
		}

		// Once that pod has finished, it no longer holds anything open.
		tc.pod.Status.Phase = corev1.PodSucceeded
		if _, err := cs.CoreV1().Pods("shop").Update(ctx, tc.pod, metav1.UpdateOptions{}); err != nil {
			t.Fatal(err)
		}
		if _, err := r.Validate(ctx, "checkout", params); err != nil {
			t.Errorf("%s: a finished pod: %v", name, err)
		}
	}
}

func TestIsolateOnceAtATimeAndListsBounded(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	var lists []metav1.ListOptions
	cs.PrependReactor("list", "networkpolicies", func(a k8stesting.Action) (bool, runtime.Object, error) {
		lists = append(lists, a.(k8stesting.ListActionImpl).GetListOptions())
		return false, nil, nil
	})
	r := isolator(cs, testPatients)
	params := map[string]any{"workload": "deployment/checkout"}
	target, err := r.Validate(ctx, "checkout", params)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Validate(ctx, "checkout", params); err == nil || !strings.Contains(err.Error(), "already isolated") {
		t.Fatalf("second isolation: %v", err)
	}
	if lists[0].Limit != maxIsolations || lists[0].LabelSelector != "app.kubernetes.io/managed-by=heal-k8s,heals.dev/patient=checkout" {
		t.Fatalf("list: %+v", lists[0])
	}
	cs.PrependReactor("list", "networkpolicies", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, &networkingv1.NetworkPolicyList{ListMeta: metav1.ListMeta{Continue: "more"}}, nil
	})
	if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-7d9f-abcde"}); err == nil || !strings.Contains(err.Error(), "more than") {
		t.Fatalf("a truncated list must be refused, got %v", err)
	}
}

// Apply checks the target is still the one validated.
func TestIsolateApplyRechecksTheTarget(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	r := isolator(cs, testPatients)
	target, _ := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	d, _ := cs.AppsV1().Deployments("shop").Get(ctx, "checkout", metav1.GetOptions{})
	_ = cs.AppsV1().Deployments("shop").Delete(ctx, "checkout", metav1.DeleteOptions{})
	d.UID, d.ResourceVersion = "d-new", ""
	_, _ = cs.AppsV1().Deployments("shop").Create(ctx, d, metav1.CreateOptions{})
	if _, err := r.Apply(ctx, target); err == nil {
		t.Fatal("want an error for a replaced deployment")
	}
	if len(policies(t, cs, "shop")) != 1 {
		t.Fatal("a policy was made")
	}
}

func TestIsolateAllowList(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	// Its default-deny closes ingress, which an isolation would keep closed
	// (TestIsolateNeverOpensWhatAPolicyClosed).
	if err := cs.NetworkingV1().NetworkPolicies("shop").Delete(ctx, "default-deny", metav1.DeleteOptions{}); err != nil {
		t.Fatal(err)
	}
	keep, err := ParseKeepEgress("10.96.0.20/32:7443")
	if err != nil {
		t.Fatal(err)
	}
	r := isolator(cs, testPatients, keep...)
	target, err := r.Validate(ctx, "checkout", map[string]any{
		"workload": "deployment/checkout",
		"dns":      false,
		"allow_ingress": []any{
			map[string]any{"namespace": "monitoring", "pods": map[string]any{"app": "prometheus"}, "ports": []any{map[string]any{"port": float64(9090)}}},
		},
		"allow_egress": []any{
			map[string]any{"cidr": "10.1.0.0/16", "ports": []any{map[string]any{"port": float64(5432), "protocol": "TCP"}}},
			map[string]any{"pods": map[string]any{"app": "redis"}},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	spec := ours(t, cs).Spec
	if len(spec.Ingress) != 1 || spec.Ingress[0].From[0].NamespaceSelector.MatchLabels[corev1.LabelMetadataName] != "monitoring" ||
		spec.Ingress[0].From[0].PodSelector.MatchLabels["app"] != "prometheus" || spec.Ingress[0].Ports[0].Port.IntVal != 9090 {
		t.Errorf("ingress %+v", spec.Ingress)
	}
	// No DNS (dns: false); the operator's kept egress first, then params.
	if len(spec.Egress) != 3 || spec.Egress[0].To[0].IPBlock.CIDR != "10.96.0.20/32" || spec.Egress[0].Ports[0].Port.IntVal != 7443 ||
		spec.Egress[1].To[0].IPBlock.CIDR != "10.1.0.0/16" || spec.Egress[2].To[0].PodSelector.MatchLabels["app"] != "redis" ||
		spec.Egress[2].To[0].NamespaceSelector != nil {
		t.Errorf("egress %+v", spec.Egress)
	}
}

func TestIsolateParamsAreValidatedAndCapped(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	r := isolator(cs, testPatients)
	rule := func(m map[string]any) []any { return []any{m} }
	many := func(n int, item any) []any {
		out := make([]any, n)
		for i := range out {
			out[i] = item
		}
		return out
	}
	labels := map[string]any{}
	for i := range MaxPeerLabels + 1 {
		labels[fmt.Sprintf("l%d", i)] = "v"
	}
	port := map[string]any{"port": float64(80)}
	for name, extra := range map[string]map[string]any{
		"dns not bool":        {"dns": "yes"},
		"rules not a list":    {"allow_egress": map[string]any{"cidr": "10.0.0.0/8"}},
		"too many rules":      {"allow_egress": many(MaxAllowRules+1, map[string]any{"cidr": "10.0.0.0/8"})},
		"rule not an object":  {"allow_ingress": []any{"10.0.0.0/8"}},
		"no peer":             {"allow_egress": rule(map[string]any{"ports": []any{port}})},
		"unknown field":       {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "except": []any{}})},
		"cidr and namespace":  {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "namespace": "a"})},
		"everything v4":       {"allow_egress": rule(map[string]any{"cidr": "0.0.0.0/0"})},
		"everything v6":       {"allow_egress": rule(map[string]any{"cidr": "::/0"})},
		"too wide v4":         {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/7"})},
		"too wide v6":         {"allow_egress": rule(map[string]any{"cidr": "fc00::/15"})},
		"v4-mapped, all":      {"allow_egress": rule(map[string]any{"cidr": "::ffff:0:0/96"})},
		"v4-mapped, narrow":   {"allow_egress": rule(map[string]any{"cidr": "::ffff:10.0.0.0/120"})},
		"not canonical":       {"allow_egress": rule(map[string]any{"cidr": "10.1.2.3/8"})},
		"not a cidr":          {"allow_egress": rule(map[string]any{"cidr": "example.com"})},
		"cidr not string":     {"allow_egress": rule(map[string]any{"cidr": float64(10)})},
		"bad namespace":       {"allow_ingress": rule(map[string]any{"namespace": "Not_A_NS"})},
		"empty pods":          {"allow_ingress": rule(map[string]any{"pods": map[string]any{}})},
		"too many labels":     {"allow_ingress": rule(map[string]any{"pods": labels})},
		"bad label key":       {"allow_ingress": rule(map[string]any{"pods": map[string]any{"a b": "v"}})},
		"bad label value":     {"allow_ingress": rule(map[string]any{"pods": map[string]any{"app": strings.Repeat("x", 64)}})},
		"label value not str": {"allow_ingress": rule(map[string]any{"pods": map[string]any{"app": float64(1)}})},
		"empty ports":         {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "ports": []any{}})},
		"too many ports":      {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "ports": many(MaxRulePorts+1, port)})},
		"port zero":           {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "ports": []any{map[string]any{"port": float64(0)}}})},
		"port too big":        {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "ports": []any{map[string]any{"port": float64(65536)}}})},
		"port fraction":       {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "ports": []any{map[string]any{"port": 80.5}}})},
		"port string":         {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "ports": []any{map[string]any{"port": "80"}}})},
		"bad protocol":        {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "ports": []any{map[string]any{"port": float64(80), "protocol": "ICMP"}}})},
		"port unknown field":  {"allow_egress": rule(map[string]any{"cidr": "10.0.0.0/8", "ports": []any{map[string]any{"port": float64(80), "endPort": float64(90)}}})},
	} {
		params := map[string]any{"workload": "deployment/checkout"}
		for k, v := range extra {
			params[k] = v
		}
		if _, err := r.Validate(ctx, "checkout", params); err == nil {
			t.Errorf("%s: want a refusal", name)
		}
	}
	// At the caps: accepted.
	ok := map[string]any{"workload": "deployment/checkout",
		"allow_egress": many(MaxAllowRules, map[string]any{"cidr": "fd00::/16", "ports": many(MaxRulePorts, port)})}
	if _, err := r.Validate(ctx, "checkout", ok); err != nil {
		t.Fatalf("at the caps: %v", err)
	}
}

func TestParseKeepEgress(t *testing.T) {
	rules, err := ParseKeepEgress(" 10.96.0.20/32:7443, fd00::1/128:53/udp ")
	if err != nil {
		t.Fatal(err)
	}
	if len(rules) != 2 || *rules[1].Ports[0].Protocol != corev1.ProtocolUDP || rules[1].To[0].IPBlock.CIDR != "fd00::1/128" {
		t.Fatalf("rules %+v", rules)
	}
	if rules, err := ParseKeepEgress(""); err != nil || len(rules) != 0 {
		t.Fatalf("empty: %v %v", rules, err)
	}
	for _, bad := range []string{"10.0.0.1", "10.0.0.0/8:x", "0.0.0.0/0:443", "10.0.0.0/8:0", "10.0.0.0/8:443/icmp",
		strings.TrimSuffix(strings.Repeat("10.0.0.0/8:1,", MaxAllowRules+1), ",")} {
		if _, err := ParseKeepEgress(bad); err == nil {
			t.Errorf("%q: want an error", bad)
		}
	}
}

// NetworkPolicies add up: another policy that selects the target and allows
// traffic would keep it open, so the isolation is refused and names it. A
// policy that only denies, or selects other pods, doesn't matter.
func TestIsolateRefusedWhileAnotherPolicyKeepsTheTargetOpen(t *testing.T) {
	ctx := context.Background()
	allowAll := []networkingv1.NetworkPolicyIngressRule{{}}
	cases := map[string]struct {
		policy networkingv1.NetworkPolicySpec
		open   bool
	}{
		"allows ingress to the app":   {networkingv1.NetworkPolicySpec{PodSelector: metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}}, Ingress: allowAll}, true},
		"allows egress for every pod": {networkingv1.NetworkPolicySpec{Egress: []networkingv1.NetworkPolicyEgressRule{{}}, PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeEgress}}, true},
		"selects by expression":       {networkingv1.NetworkPolicySpec{PodSelector: metav1.LabelSelector{MatchExpressions: []metav1.LabelSelectorRequirement{{Key: PatientLabel, Operator: metav1.LabelSelectorOpExists}}}, Ingress: allowAll}, true},
		"allows another app":          {networkingv1.NetworkPolicySpec{PodSelector: metav1.LabelSelector{MatchLabels: map[string]string{"app": "payments"}}, Ingress: allowAll}, false},
		"only denies":                 {networkingv1.NetworkPolicySpec{PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeIngress, networkingv1.PolicyTypeEgress}}, false},
		"egress rules, ingress only":  {networkingv1.NetworkPolicySpec{Egress: []networkingv1.NetworkPolicyEgressRule{{}}, PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeIngress}}, false},
	}
	for name, c := range cases {
		for _, workload := range []string{"deployment/checkout", "pod/checkout-7d9f-abcde"} {
			cs := netCluster()
			p := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: "allow-it", Namespace: "shop"}, Spec: c.policy}
			if _, err := cs.NetworkingV1().NetworkPolicies("shop").Create(ctx, p, metav1.CreateOptions{}); err != nil {
				t.Fatal(err)
			}
			r := isolator(cs, testPatients)
			_, err := r.Validate(ctx, "checkout", map[string]any{"workload": workload})
			if c.open && (err == nil || !strings.Contains(err.Error(), "allow-it")) {
				t.Errorf("%s, %s: want a refusal naming the policy, got %v", name, workload, err)
			}
			if !c.open && err != nil {
				t.Errorf("%s, %s: %v", name, workload, err)
			}
		}
	}

	// One made between Validate and Apply is caught by Apply.
	cs := netCluster()
	r := isolator(cs, testPatients)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	late := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: "late", Namespace: "shop"}, Spec: cases["allows ingress to the app"].policy}
	if _, err := cs.NetworkingV1().NetworkPolicies("shop").Create(ctx, late, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err == nil || !strings.Contains(err.Error(), "late") {
		t.Fatalf("apply: want a refusal naming the policy, got %v", err)
	}
	if len(policies(t, cs, "shop")) != 2 {
		t.Fatal("a policy was made")
	}

	// Too many policies to tell: refused.
	cs = netCluster()
	cs.PrependReactor("list", "networkpolicies", func(a k8stesting.Action) (bool, runtime.Object, error) {
		if a.(k8stesting.ListActionImpl).GetListOptions().LabelSelector == "" {
			return true, &networkingv1.NetworkPolicyList{ListMeta: metav1.ListMeta{Continue: "more"}}, nil
		}
		return false, nil, nil
	})
	if _, err := isolator(cs, testPatients).Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil || !strings.Contains(err.Error(), "can't be told") {
		t.Fatalf("a truncated list must be refused, got %v", err)
	}
}

// A half-made isolation is cleaned up with a context of its own: the step's
// may be the reason it failed.
func TestIsolateCleanupOutlivesTheStepsContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cleanup, done := cleanupContext(ctx)
	defer done()
	cancel()
	if cleanup.Err() != nil {
		t.Fatal("the cleanup context ended with the step's")
	}
	if _, ok := cleanup.Deadline(); !ok {
		t.Fatal("the cleanup context has no bound")
	}

	// The pod label fails because the step's context ended: the policy goes
	// anyway, and a policy that can't be deleted is reported.
	for _, deleteFails := range []bool{false, true} {
		ctx, cancel := context.WithCancel(context.Background())
		cs := netCluster()
		cs.PrependReactor("patch", "pods", func(k8stesting.Action) (bool, runtime.Object, error) {
			cancel()
			return true, nil, context.Canceled
		})
		if deleteFails {
			cs.PrependReactor("delete", "networkpolicies", func(k8stesting.Action) (bool, runtime.Object, error) {
				return true, nil, errors.New("forbidden")
			})
		}
		r := isolator(cs, testPatients)
		target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-7d9f-abcde"})
		if err != nil {
			t.Fatal(err)
		}
		_, err = r.Apply(ctx, target)
		if err == nil {
			t.Fatal("want an error")
		}
		if deleteFails != strings.Contains(err.Error(), "could not be deleted") {
			t.Errorf("delete fails %v: %v", deleteFails, err)
		}
		if want := map[bool]int{false: 1, true: 2}[deleteFails]; len(policies(t, cs, "shop")) != want {
			t.Errorf("delete fails %v: %d policies, want %d", deleteFails, len(policies(t, cs, "shop")), want)
		}
	}
}

// A Create whose answer is lost may still have made the policy: it is
// deleted by its name and id.
func TestIsolateCleansUpAfterACreateWithNoAnswer(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	cs.PrependReactor("create", "networkpolicies", func(a k8stesting.Action) (bool, runtime.Object, error) {
		p := a.(k8stesting.CreateAction).GetObject().(*networkingv1.NetworkPolicy)
		_ = cs.Tracker().Add(p)
		return true, nil, context.DeadlineExceeded
	})
	r := isolator(cs, testPatients)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("apply: %v", err)
	}
	if len(policies(t, cs, "shop")) != 1 {
		t.Fatal("the policy made without an answer was left behind")
	}
	if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err != nil {
		t.Fatalf("a later isolation is blocked: %v", err)
	}
}

// A direction that a deny-only policy already closes stays closed: the
// isolation adds no DNS, kept egress or params allow rule there, which
// would add up with that policy and open it.
func TestIsolateNeverOpensWhatAPolicyClosed(t *testing.T) {
	ctx := context.Background()
	keep, err := ParseKeepEgress("10.96.0.20/32:7443")
	if err != nil {
		t.Fatal(err)
	}
	for _, workload := range []string{"deployment/checkout", "pod/checkout-7d9f-abcde"} {
		cs := netCluster() // its default-deny closes ingress for every pod
		denyEgress := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: "deny-egress", Namespace: "shop"},
			Spec: networkingv1.NetworkPolicySpec{PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeEgress}}}
		if _, err := cs.NetworkingV1().NetworkPolicies("shop").Create(ctx, denyEgress, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
		r := isolator(cs, testPatients, keep...)
		target, err := r.Validate(ctx, "checkout", map[string]any{
			"workload":      workload,
			"allow_ingress": []any{map[string]any{"namespace": "monitoring"}},
			"allow_egress":  []any{map[string]any{"cidr": "10.1.0.0/16"}},
		})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := r.Apply(ctx, target); err != nil {
			t.Fatal(err)
		}
		spec := ours(t, cs).Spec
		if len(spec.Ingress) != 0 || len(spec.Egress) != 0 || len(spec.PolicyTypes) != 2 {
			t.Errorf("%s: the isolation opened a closed direction: %+v", workload, spec)
		}
	}
}

// For a deployment, other policies are matched against its running pods'
// labels too, not only its template's: a pod isolated earlier keeps its own
// policy's openings, and a later deployment isolation must not report the
// pod as cut off.
func TestIsolateDeploymentSeesPoliciesThatSelectOnlyItsPods(t *testing.T) {
	ctx, cs := context.Background(), netCluster()
	r := isolator(cs, testPatients)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-7d9f-abcde"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	podPolicy := ours(t, cs).Name

	_, err = r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout", "dns": false})
	if err == nil || !strings.Contains(err.Error(), podPolicy) {
		t.Fatalf("want a refusal naming the pod's policy %s, got %v", podPolicy, err)
	}

	// Too many pods to tell: refused.
	cs = netCluster()
	cs.PrependReactor("list", "pods", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, &corev1.PodList{ListMeta: metav1.ListMeta{Continue: "more"}}, nil
	})
	if _, err := isolator(cs, testPatients).Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"}); err == nil || !strings.Contains(err.Error(), "can't be told") {
		t.Fatalf("a truncated pod list must be refused, got %v", err)
	}
}

// An applied isolation warns that established connections may survive,
// unless the operator says the network plugin ends them.
func TestTheAppliedNoteFollowsWhatThePluginEnds(t *testing.T) {
	for ends, want := range map[bool]string{false: IsolationNote, true: IsolationEndsNote} {
		r := Catalogue(fake.NewClientset(), patients.Set{"checkout": {"shop"}},
			WithIsolation(Isolation{Enforced: true, EndsEstablished: ends}))["isolate_workload"]
		if got := r.(Noted).AppliedNote(); got != want {
			t.Errorf("ends established %v: note %q, want %q", ends, got, want)
		}
	}
}
