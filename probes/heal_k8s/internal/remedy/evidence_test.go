package remedy

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"unicode/utf8"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/types/known/structpb"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
)

func evidencePod(ns, name, patient string) *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns, UID: types.UID("p-" + name),
			Labels: map[string]string{"app": "checkout", PatientLabel: patient}},
		Spec: corev1.PodSpec{
			NodeName:   "node-1",
			Containers: []corev1.Container{{Name: "app", Image: "checkout:v2"}, {Name: "sidecar", Image: "envoy:1"}},
			EphemeralContainers: []corev1.EphemeralContainer{{EphemeralContainerCommon: corev1.EphemeralContainerCommon{
				Name: "debugger", Image: "busybox"}}},
		},
		Status: corev1.PodStatus{
			Phase: corev1.PodRunning,
			ContainerStatuses: []corev1.ContainerStatus{
				{Name: "app", Image: "checkout:v2", ImageID: "checkout@sha256:aaa"},
				{Name: "sidecar", Image: "envoy:1", ImageID: "envoy@sha256:bbb"},
			},
			EphemeralContainerStatuses: []corev1.ContainerStatus{{Name: "debugger", Image: "busybox", ImageID: "busybox@sha256:ccc"}},
		},
	}
}

func evidenceCluster(objs ...runtime.Object) *fake.Clientset {
	d := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", UID: "d-1", Labels: map[string]string{PatientLabel: "checkout"}},
		Spec:       appsv1.DeploymentSpec{Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}}},
	}
	selects := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: "checkout-egress", Namespace: "shop"},
		Spec: networkingv1.NetworkPolicySpec{PodSelector: metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}}}}
	other := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Name: "payments-only", Namespace: "shop"},
		Spec: networkingv1.NetworkPolicySpec{PodSelector: metav1.LabelSelector{MatchLabels: map[string]string{"app": "payments"}}}}
	all := append([]runtime.Object{d, selects, other, evidencePod("shop", "checkout-1", "checkout"),
		evidencePod("shop", "payments-1", "payments"), evidencePod("evil", "checkout-x", "checkout")}, objs...)
	return fake.NewClientset(all...)
}

func capture(t *testing.T, cs *fake.Clientset, params map[string]any, opts ...Option) map[string]any {
	t.Helper()
	r := Catalogue(cs, testPatients, opts...)["capture_evidence"]
	target, err := r.Validate(context.Background(), "checkout", params)
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(context.Background(), target)
	if err != nil {
		t.Fatal(err)
	}
	return undo.(Captured).Evidence.AsMap()
}

func TestCaptureEvidenceDescriptorIsReadOnly(t *testing.T) {
	r := Catalogue(fake.NewClientset(), testPatients)["capture_evidence"]
	d := r.Describe()
	if d.GetLevel() != 0 || d.GetReversibility() != healsv1.Reversibility_REVERSIBILITY_REVERSIBLE {
		t.Fatalf("descriptor: %v", d)
	}
	if err := r.Rollback(context.Background(), Captured{}); err != nil {
		t.Fatalf("rollback: %v", err)
	}
}

// A pod's spec, labels, images with their digests (the ephemeral debug
// container's too), the last log lines of each container (with
// --evidence-logs), and the policies that select it; not the ones that
// don't.
func TestCaptureEvidenceOfAPod(t *testing.T) {
	ev := capture(t, evidenceCluster(), map[string]any{"workload": "pod/checkout-1"}, WithEvidenceLogs(true))
	if ev["workload"] != "pod/checkout-1" || ev["namespace"] != "shop" || ev["pods_omitted"] != 0.0 || ev["logs_captured"] != true {
		t.Fatalf("evidence: %v", ev)
	}
	pods := ev["pods"].([]any)
	if len(pods) != 1 {
		t.Fatalf("pods: %v", pods)
	}
	p := pods[0].(map[string]any)
	if p["name"] != "checkout-1" || p["node"] != "node-1" || p["phase"] != "Running" || !strings.Contains(p["spec"].(string), `"image":"checkout:v2"`) ||
		!strings.Contains(p["labels"].(string), `"app":"checkout"`) {
		t.Fatalf("pod: %v", p)
	}
	digests := []string{}
	for _, i := range p["images"].([]any) {
		digests = append(digests, i.(map[string]any)["image_id"].(string))
	}
	if strings.Join(digests, ",") != "checkout@sha256:aaa,envoy@sha256:bbb,busybox@sha256:ccc" {
		t.Fatalf("digests: %v", digests)
	}
	logs := p["logs"].([]any)
	if len(logs) != 3 || logs[2].(map[string]any)["container"] != "debugger" || logs[0].(map[string]any)["lines"] != "fake logs" {
		t.Fatalf("logs: %v", logs)
	}
	nps := p["network_policies"].([]any)
	if len(nps) != 1 || nps[0].(map[string]any)["name"] != "checkout-egress" {
		t.Fatalf("policies: %v", nps)
	}
}

// A deployment's first EvidencePods pods by name, the rest counted; only
// its own patient's pods.
func TestCaptureEvidenceOfADeploymentIsBounded(t *testing.T) {
	var more []runtime.Object
	for i := 2; i <= EvidencePods+2; i++ {
		more = append(more, evidencePod("shop", fmt.Sprintf("checkout-%d", i), "checkout"))
	}
	ev := capture(t, evidenceCluster(more...), map[string]any{"workload": "deployment/checkout"})
	pods := ev["pods"].([]any)
	if len(pods) != EvidencePods || ev["pods_omitted"] != 2.0 || pods[0].(map[string]any)["name"] != "checkout-1" {
		t.Fatalf("pods %d, omitted %v", len(pods), ev["pods_omitted"])
	}
	for _, p := range pods {
		if strings.HasPrefix(p.(map[string]any)["name"].(string), "payments") {
			t.Fatal("another patient's pod was captured")
		}
	}
}

// Every string is valid UTF-8 (proto3 refuses to send anything else) and
// within its bound; the whole evidence within EvidenceBytes, pods past it
// left out and counted.
func TestCaptureEvidenceIsBoundedAndValidUTF8(t *testing.T) {
	huge := evidencePod("shop", "checkout-0", "checkout")
	huge.Spec.Containers[0].Args = []string{strings.Repeat("\xff", EvidenceSpecBytes)}
	more := []runtime.Object{huge}
	for i := 2; i <= EvidencePods; i++ {
		p := evidencePod("shop", fmt.Sprintf("checkout-%d", i), "checkout")
		for c := 0; c < 20; c++ {
			p.Spec.Containers = append(p.Spec.Containers, corev1.Container{Name: fmt.Sprintf("c%d-%s", c, strings.Repeat("x", 600))})
			p.Status.ContainerStatuses = append(p.Status.ContainerStatuses, corev1.ContainerStatus{Name: fmt.Sprint(c), ImageID: strings.Repeat("é", 400)})
		}
		more = append(more, p)
	}
	cs := evidenceCluster(more...)
	for i := 0; i < 20; i++ {
		_, _ = cs.NetworkingV1().NetworkPolicies("shop").Create(context.Background(), &networkingv1.NetworkPolicy{
			ObjectMeta: metav1.ObjectMeta{Name: fmt.Sprintf("np-%d", i), Namespace: "shop"},
			Spec: networkingv1.NetworkPolicySpec{PodSelector: metav1.LabelSelector{MatchLabels: map[string]string{"app": "checkout"}},
				Egress: []networkingv1.NetworkPolicyEgressRule{{To: []networkingv1.NetworkPolicyPeer{{IPBlock: &networkingv1.IPBlock{CIDR: "10.0.0.0/8", Except: []string{strings.Repeat("1", 3000)}}}}}}},
		}, metav1.CreateOptions{})
	}
	r := Catalogue(cs, testPatients, WithEvidenceLogs(true))["capture_evidence"]
	target, err := r.Validate(context.Background(), "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(context.Background(), target)
	if err != nil {
		t.Fatal(err)
	}
	s := undo.(Captured).Evidence
	b, err := protojson.Marshal(s)
	if err != nil || len(b) > EvidenceBytes+EvidenceBytes/4 {
		t.Fatalf("evidence %d bytes (%v)", len(b), err)
	}
	ev := s.AsMap()
	first := ev["pods"].([]any)[0].(map[string]any)
	if spec := first["spec"].(string); len(spec) > EvidenceSpecBytes || !utf8.ValidString(spec) || first["spec_truncated"] != true {
		t.Fatalf("spec: %d bytes, truncated %v", len(spec), first["spec_truncated"])
	}
	if n := len(first["network_policies"].([]any)); n != EvidencePolicies || first["network_policies_omitted"] != float64(21-EvidencePolicies) {
		t.Fatalf("policies %d, omitted %v", n, first["network_policies_omitted"])
	}
	captured := len(ev["pods"].([]any))
	if captured != EvidencePods || ev["pods_omitted"] != 1.0 {
		t.Fatalf("captured %d, omitted %v", captured, ev["pods_omitted"])
	}

	// Past the evidence's byte bound, the pods that don't fit are left out
	// and counted.
	evidenceBytes = 40 * 1024
	defer func() { evidenceBytes = EvidenceBytes }()
	undo, err = r.Apply(context.Background(), target)
	if err != nil {
		t.Fatal(err)
	}
	b, _ = protojson.Marshal(undo.(Captured).Evidence)
	ev = undo.(Captured).Evidence.AsMap()
	if kept := len(ev["pods"].([]any)); kept == 0 || kept == EvidencePods || float64(kept)+ev["pods_omitted"].(float64) != EvidencePods+1 || len(b) > 50*1024 {
		t.Fatalf("under a 40 KiB bound: %d pods kept, %v omitted, %d bytes", kept, ev["pods_omitted"], len(b))
	}
	for _, p := range ev["pods"].([]any) {
		pm := p.(map[string]any)
		if len(pm["images"].([]any)) > EvidenceStatuses || len(pm["logs"].([]any)) > EvidenceContainers {
			t.Fatalf("pod %v: %d images, %d logs", pm["name"], len(pm["images"].([]any)), len(pm["logs"].([]any)))
		}
	}
}

// A container log that can't be read is recorded with its error; the pod
// and the rest are still captured.
func TestCaptureEvidenceRecordsWhatItCantRead(t *testing.T) {
	cs := evidenceCluster()
	cs.PrependReactor("get", "pods", func(a k8stesting.Action) (bool, runtime.Object, error) {
		if a.GetSubresource() == "log" {
			return true, nil, errors.New("logs unavailable")
		}
		return false, nil, nil
	})
	cs.PrependReactor("list", "networkpolicies", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("forbidden")
	})
	ev := capture(t, cs, map[string]any{"workload": "pod/checkout-1"}, WithEvidenceLogs(true))
	if ev["network_policies_error"] != "forbidden" {
		t.Fatalf("policies error: %v", ev["network_policies_error"])
	}
	p := ev["pods"].([]any)[0].(map[string]any)
	if p["name"] != "checkout-1" || !strings.Contains(p["logs"].([]any)[0].(map[string]any)["error"].(string), "logs unavailable") {
		t.Fatalf("pod: %v", p)
	}
}

// Logs can hold secrets and evidence is kept for good: without
// --evidence-logs no log is read (no pods/log request at all) and the
// evidence says so; everything else is still captured.
func TestCaptureEvidenceLeavesLogsOutByDefault(t *testing.T) {
	cs := evidenceCluster()
	read := 0
	cs.PrependReactor("get", "pods", func(a k8stesting.Action) (bool, runtime.Object, error) {
		if a.GetSubresource() == "log" {
			read++
		}
		return false, nil, nil
	})
	ev := capture(t, cs, map[string]any{"workload": "pod/checkout-1"})
	p := ev["pods"].([]any)[0].(map[string]any)
	if read != 0 || ev["logs_captured"] != false || p["logs"] != nil || p["logs_omitted"] != nil {
		t.Fatalf("%d log reads, logs_captured %v, logs %v", read, ev["logs_captured"], p["logs"])
	}
	if p["name"] != "checkout-1" || len(p["images"].([]any)) != 3 || len(p["network_policies"].([]any)) != 1 || p["spec"] == "" {
		t.Fatalf("pod: %v", p)
	}
	d := Catalogue(cs, testPatients)["capture_evidence"].Describe().GetDescription()
	if strings.Contains(d, "log") || !strings.Contains(Catalogue(cs, testPatients, WithEvidenceLogs(true))["capture_evidence"].Describe().GetDescription(), "log lines (redacted)") {
		t.Fatalf("description: %q", d)
	}
}

// With --evidence-logs, obvious secrets in the log lines are redacted
// before they leave heal-k8s.
func TestCaptureEvidenceRedactsLogs(t *testing.T) {
	cs := evidenceCluster()
	logged := "GET / Authorization: Bearer eyJhbGciOi.secretpart\n" +
		"db password=hunter2 user=app\n" +
		`{"api_key":"sk-live-123","level":"info"}` + "\n" +
		"-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEA\n-----END RSA PRIVATE KEY-----\nafter\n" +
		"-----BEGIN PRIVATE KEY-----\nMIIEcutshort"
	orig := readLog
	defer func() { readLog = orig }()
	readLog = func(context.Context, kubernetes.Interface, corev1.Pod, *corev1.PodLogOptions) ([]byte, error) {
		return []byte(logged), nil
	}
	ev := capture(t, cs, map[string]any{"workload": "pod/checkout-1"}, WithEvidenceLogs(true))
	got := ev["pods"].([]any)[0].(map[string]any)["logs"].([]any)[0].(map[string]any)["lines"].(string)
	for _, secret := range []string{"eyJhbGciOi", "secretpart", "hunter2", "sk-live-123", "MIIEpAIBAAKCAQEA", "MIIEcutshort"} {
		if strings.Contains(got, secret) {
			t.Fatalf("%q left in %q", secret, got)
		}
	}
	for _, kept := range []string{"GET / Authorization: [REDACTED]", "password=[REDACTED] user=app", `"api_key":"[REDACTED]","level":"info"`, "\nafter\n"} {
		if !strings.Contains(got, kept) {
			t.Fatalf("%q not in %q", kept, got)
		}
	}
}

func TestRedact(t *testing.T) {
	for in, want := range map[string]string{
		"curl -H 'Authorization: Basic dXNlcjpwYXNz'": "curl -H 'Authorization: [REDACTED]'",
		"sent bearer abcdefgh12345678 upstream":       "sent bearer [REDACTED] upstream",
		"TOKEN=abc&next=1":                            "TOKEN=[REDACTED]&next=1",
		"client_secret: s3cr3t, retries: 3":           "client_secret: [REDACTED], retries: 3",
		"DB_PASSWORD='p@ss' ok":                       "DB_PASSWORD='[REDACTED]' ok",
		"a bearer of bad news":                        "a bearer of bad news",
		"nothing secret here":                         "nothing secret here",
	} {
		if got := redact(in); got != want {
			t.Errorf("redact(%q) = %q, want %q", in, got, want)
		}
	}
}

// Only the patient's own pod or deployment in its namespaces; and Apply
// reads it again: replaced or relabelled since validation, nothing is
// captured.
func TestCaptureEvidenceOnlyOfThePatientsWorkload(t *testing.T) {
	ctx, cs := context.Background(), evidenceCluster()
	r := Catalogue(cs, testPatients)["capture_evidence"]
	for _, params := range []map[string]any{
		{"workload": "pod/payments-1"},
		{"workload": "pod/checkout-x", "namespace": "evil"},
		{"workload": "deployment/nope"},
		{"workload": "service/checkout"},
	} {
		if _, err := r.Validate(ctx, "checkout", params); err == nil {
			t.Errorf("%v: captured", params)
		}
	}
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-1"})
	if err != nil {
		t.Fatal(err)
	}
	p, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-1", metav1.GetOptions{})
	p.Labels[PatientLabel] = "payments"
	_, _ = cs.CoreV1().Pods("shop").Update(ctx, p, metav1.UpdateOptions{})
	if _, err := r.Apply(ctx, target); err == nil || !strings.Contains(err.Error(), "not the one validated") {
		t.Fatalf("relabelled pod: want a refusal, got %v", err)
	}
	target, err = r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	_ = cs.AppsV1().Deployments("shop").Delete(ctx, "checkout", metav1.DeleteOptions{})
	if _, err := r.Apply(ctx, target); err == nil {
		t.Fatal("a deleted deployment: captured")
	}
}

func TestCutKeepsCharactersWhole(t *testing.T) {
	if got := cut("aé", 2); got != "a" {
		t.Fatalf("cut: %q", got)
	}
	if got := cut("a\xffb", 10); got != "a�b" {
		t.Fatalf("cut: %q", got)
	}
	if _, err := structpb.NewValue(cut(strings.Repeat("\xff", 10), 7)); err != nil {
		t.Fatal(err)
	}
}
