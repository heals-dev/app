package remedy

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
	"k8s.io/apimachinery/pkg/util/wait"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/clientcmd"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

// TestIsolateOnKind isolates a real deployment and pod and checks the traffic,
// on a cluster whose network plugin enforces NetworkPolicy (kind's kindnet
// does). It runs only with HEALS_KIND_KUBECONFIG set, needs kubectl, and
// makes and deletes the namespace heals-isolate-e2e:
//
//	kind create cluster --name heals-netpol --kubeconfig /tmp/kc
//	HEALS_KIND_KUBECONFIG=/tmp/kc go test -run TestIsolateOnKind -v ./internal/remedy
func TestIsolateOnKind(t *testing.T) {
	kc := os.Getenv("HEALS_KIND_KUBECONFIG")
	if kc == "" {
		t.Skip("HEALS_KIND_KUBECONFIG not set")
	}
	const ns = "heals-isolate-e2e"
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	cfg, err := clientcmd.BuildConfigFromFlags("", kc)
	if err != nil {
		t.Fatal(err)
	}
	cs := kubernetes.NewForConfigOrDie(cfg)
	if _, err := cs.CoreV1().Namespaces().Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}}, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cs.CoreV1().Namespaces().Delete(context.Background(), ns, metav1.DeleteOptions{}) })

	// checkout serves HTTP on 8080; client is another patient's workload.
	deploy := func(name, patient string, cmd ...string) {
		labels := map[string]string{"app": name, PatientLabel: patient}
		one := int32(1)
		d := &appsv1.Deployment{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns, Labels: map[string]string{PatientLabel: patient}},
			Spec: appsv1.DeploymentSpec{
				Replicas: &one,
				Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": name}},
				Template: corev1.PodTemplateSpec{
					ObjectMeta: metav1.ObjectMeta{Labels: labels},
					Spec: corev1.PodSpec{Containers: []corev1.Container{{
						Name: "main", Image: "busybox:1.36", Command: cmd,
					}}},
				},
			},
		}
		if _, err := cs.AppsV1().Deployments(ns).Create(ctx, d, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
		svc := &corev1.Service{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns},
			Spec: corev1.ServiceSpec{Selector: map[string]string{"app": name},
				Ports: []corev1.ServicePort{{Port: 8080, TargetPort: intstr.FromInt32(8080)}}},
		}
		if _, err := cs.CoreV1().Services(ns).Create(ctx, svc, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	serve := []string{"sh", "-c", "echo ok > /tmp/index.html && httpd -f -p 8080 -h /tmp"}
	deploy("checkout", "checkout", serve...)
	deploy("client", "client", serve...)
	pod := func(app string) string {
		var name string
		_ = wait.PollUntilContextTimeout(ctx, time.Second, 3*time.Minute, true, func(ctx context.Context) (bool, error) {
			list, err := cs.CoreV1().Pods(ns).List(ctx, metav1.ListOptions{LabelSelector: "app=" + app})
			if err != nil || len(list.Items) != 1 {
				return false, nil
			}
			p := list.Items[0]
			for _, c := range p.Status.Conditions {
				if c.Type == corev1.PodReady && c.Status == corev1.ConditionTrue {
					name = p.Name
					return true, nil
				}
			}
			return false, nil
		})
		if name == "" {
			t.Fatalf("no ready %s pod", app)
		}
		return name
	}
	checkoutPod, clientPod := pod("checkout"), pod("client")

	// reach runs wget in from's pod; true when it got the page.
	reach := func(from, url string) bool {
		out, err := exec.CommandContext(ctx, "kubectl", "--kubeconfig", kc, "-n", ns, "exec", from, "--",
			"wget", "-q", "-T", "3", "-O", "-", url).CombinedOutput()
		return err == nil && strings.TrimSpace(string(out)) == "ok"
	}
	resolves := func(from, host string) bool {
		return exec.CommandContext(ctx, "kubectl", "--kubeconfig", kc, "-n", ns, "exec", from, "--",
			"nslookup", host).Run() == nil
	}
	// eventually waits for the plugin to apply a policy change.
	eventually := func(what string, cond func() bool) {
		t.Helper()
		for range 15 {
			if cond() {
				t.Logf("ok: %s", what)
				return
			}
			time.Sleep(2 * time.Second)
		}
		t.Fatalf("never: %s", what)
	}
	toCheckout, toClient := "http://checkout:8080/index.html", "http://client:8080/index.html"
	eventually("client reaches checkout before", func() bool { return reach(clientPod, toCheckout) })
	eventually("checkout reaches client before", func() bool { return reach(checkoutPod, toClient) })

	r := Catalogue(cs, patients.Set{"checkout": {ns}}, WithIsolation(Isolation{Enforced: true}))["isolate_workload"]
	for _, workload := range []string{"deployment/checkout", "pod/" + checkoutPod} {
		target, err := r.Validate(ctx, "checkout", map[string]any{"workload": workload})
		if err != nil {
			t.Fatal(err)
		}
		undo, err := r.Apply(ctx, target)
		if err != nil {
			t.Fatal(err)
		}
		t.Logf("%s isolated", workload)
		eventually(workload+": client can't reach checkout", func() bool { return !reach(clientPod, toCheckout) })
		eventually(workload+": checkout can't reach client", func() bool { return !reach(checkoutPod, toClient) })
		eventually(workload+": checkout still resolves names", func() bool { return resolves(checkoutPod, "client."+ns+".svc.cluster.local") })
		if !reach(clientPod, toClient) {
			t.Fatal("client lost its own traffic")
		}
		if _, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/client"}); err == nil {
			t.Fatal("another patient's deployment was accepted")
		}

		if err := r.Rollback(ctx, undo); err != nil {
			t.Fatal(err)
		}
		eventually(workload+": client reaches checkout after rollback", func() bool { return reach(clientPod, toCheckout) })
		eventually(workload+": checkout reaches client after rollback", func() bool { return reach(checkoutPod, toClient) })
		if err := r.Rollback(ctx, undo); err == nil {
			t.Fatal("a second rollback succeeded")
		}
		left, _ := cs.NetworkingV1().NetworkPolicies(ns).List(ctx, metav1.ListOptions{})
		if len(left.Items) != 0 {
			t.Fatalf("policies left: %d", len(left.Items))
		}
	}
}
