package remedy

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
)

// plugin is an Enforcement that enforces a pod once it has been asked
// about it `after` times; with after < 0, never. It records what it saw.
type plugin struct {
	mu    sync.Mutex
	after int
	asked map[string]int
	want  map[string]map[string]string
	uids  map[string]types.UID
	err   error
}

func newPlugin(after int) *plugin {
	return &plugin{after: after, asked: map[string]int{}, want: map[string]map[string]string{}, uids: map[string]types.UID{}}
}

func (*plugin) Name() string { return "test-plugin" }

func (p *plugin) Enforced(_ context.Context, ns, pod string, uid types.UID, want map[string]string) (bool, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	k := ns + "/" + pod
	p.asked[k]++
	p.want[k], p.uids[k] = want, uid
	if p.err != nil {
		return false, p.err
	}
	return p.after >= 0 && p.asked[k] > p.after, nil
}

func checked(cs *fake.Clientset, name string, e Enforcement, timeout time.Duration) Remedy {
	return Catalogue(cs, testPatients, WithIsolation(Isolation{Enforced: true, Check: e, CheckTimeout: timeout}))[name]
}

func fastPoll(t *testing.T) {
	old := enforcementPoll
	enforcementPoll = 5 * time.Millisecond
	t.Cleanup(func() { enforcementPoll = old })
}

// With a check, a pod denied egress on its own is reported applied only once
// the plugin enforces the policy on it with its new isolation label.
func TestDenyEgressWaitsUntilThePluginEnforcesIt(t *testing.T) {
	fastPoll(t)
	ctx, cs := context.Background(), netCluster()
	p := newPlugin(3)
	r := checked(cs, "deny_egress", p, time.Second)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "pod/checkout-7d9f-abcde"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	k := "shop/checkout-7d9f-abcde"
	pod, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-7d9f-abcde", metav1.GetOptions{})
	if p.asked[k] != 4 || p.uids[k] != pod.UID {
		t.Fatalf("asked %d times about uid %q", p.asked[k], p.uids[k])
	}
	if id := pod.Labels[IsolationLabel]; id == "" || p.want[k][IsolationLabel] != id || p.want[k][PatientLabel] != "checkout" {
		t.Fatalf("waited for %v, pod labels %v", p.want[k], pod.Labels)
	}
	if tm, ok := r.(Timed); !ok || tm.RunTimeout() <= time.Second {
		t.Fatal("a checked isolation must ask for a step deadline longer than its wait")
	}
}

// A policy the plugin doesn't enforce in time is undone, the pod's label
// taken off again, and the step fails: never applied while traffic flows.
func TestAnIsolationNotEnforcedInTimeIsUndoneAndFails(t *testing.T) {
	fastPoll(t)
	for _, name := range []string{"deny_egress", "isolate_workload"} {
		for _, workload := range []string{"pod/checkout-7d9f-abcde", "deployment/checkout"} {
			ctx, cs := context.Background(), netCluster()
			p := newPlugin(-1)
			p.err = errors.New("ciliumendpoints not found")
			r := checked(cs, name, p, 50*time.Millisecond)
			target, err := r.Validate(ctx, "checkout", map[string]any{"workload": workload})
			if err != nil {
				t.Fatal(err)
			}
			_, err = r.Apply(ctx, target)
			if err == nil || !strings.Contains(err.Error(), "did not enforce") || !strings.Contains(err.Error(), "undone") || !strings.Contains(err.Error(), "ciliumendpoints not found") {
				t.Fatalf("%s %s: want a failure saying it was undone, got %v", name, workload, err)
			}
			for n := range policies(t, cs, "shop") {
				if n != "default-deny" {
					t.Fatalf("%s %s: policy %s left behind", name, workload, n)
				}
			}
			pod, _ := cs.CoreV1().Pods("shop").Get(ctx, "checkout-7d9f-abcde", metav1.GetOptions{})
			if _, has := pod.Labels[IsolationLabel]; has {
				t.Fatalf("%s %s: the isolation label stayed on the pod", name, workload)
			}
		}
	}
}

// A deployment's pods are each waited for, by the labels the policy selects.
func TestADeploymentIsolationWaitsForEachPod(t *testing.T) {
	fastPoll(t)
	ctx, cs := context.Background(), netCluster()
	p := newPlugin(1)
	r := checked(cs, "isolate_workload", p, time.Second)
	target, err := r.Validate(ctx, "checkout", map[string]any{"workload": "deployment/checkout"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Apply(ctx, target); err != nil {
		t.Fatal(err)
	}
	k := "shop/checkout-7d9f-abcde"
	if p.asked[k] != 2 || p.want[k][PatientLabel] != "checkout" || p.want[k]["app"] != "checkout" {
		t.Fatalf("asked %d times for %v", p.asked[k], p.want[k])
	}
	if len(p.asked) != 1 {
		t.Fatalf("asked about pods outside the deployment: %v", p.asked)
	}
}

// Without a check nothing is asked and the step deadline is the executor's.
func TestNoCheckNoWait(t *testing.T) {
	r := denier(netCluster())
	if tm, ok := r.(Timed); !ok || tm.RunTimeout() != 0 {
		t.Fatal("an unchecked isolation needs no longer deadline")
	}
}

func TestCiliumEndpointReading(t *testing.T) {
	want := map[string]string{"heals.dev/isolation": "abc", "heals.dev/patient": "payments"}
	cep := func(owner, state string, labels ...string) []byte {
		l := `"` + strings.Join(labels, `","`) + `"`
		if len(labels) == 0 {
			l = ""
		}
		return []byte(`{"metadata":{"ownerReferences":[{"kind":"Pod","uid":"` + owner + `"}]},"status":{"state":"` + state + `","identity":{"labels":[` + l + `]}}}`)
	}
	all := []string{"k8s:app=payments", "k8s:heals.dev/patient=payments", "k8s:heals.dev/isolation=abc"}
	for _, c := range []struct {
		raw  []byte
		want bool
	}{
		{cep("u1", "ready", all...), true},
		{cep("u1", "regenerating", all...), false}, // policy not in place yet
		{cep("u1", "ready", all[:2]...), false},    // label not taken in yet
		{cep("u2", "ready", all...), false},        // another pod's endpoint
		{cep("u1", "ready", "k8s:heals.dev/isolation=abcd", all[1]), false},
	} {
		got, err := ciliumEnforced(c.raw, "u1", want)
		if err != nil || got != c.want {
			t.Errorf("%s: got %v, %v", c.raw, got, err)
		}
	}
	if _, err := ciliumEnforced([]byte("not json"), "u1", want); err == nil {
		t.Error("want an error for a bad endpoint")
	}
}
