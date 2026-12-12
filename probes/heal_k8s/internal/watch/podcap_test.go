package watch

import (
	"bytes"
	"context"
	"fmt"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/kubernetes/fake"
)

func labelled(ns, patient, name string) *corev1.Pod {
	return &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns, Labels: map[string]string{detect.PatientLabel: patient}}}
}

// A share holds at most its pods: past it a pod's events are dropped, once
// logged; another share keeps its room; a deleted pod frees its place.
func TestThePodCacheHasAShareForEachPatientAndNamespace(t *testing.T) {
	var out bytes.Buffer
	allow := func(patient, ns string) bool { return ns == "shop" && (patient == "checkout" || patient == "pay") }
	c := NewPodCap(2, Shares([]string{"shop"}, map[string][]string{"checkout": {"shop"}, "pay": {"shop"}}), allow,
		slog.New(slog.NewTextHandler(&out, nil)))

	pass := func(typ watch.EventType, p *corev1.Pod) bool {
		_, ok := c.event(watch.Event{Type: typ, Object: p})
		return ok
	}
	for i := range 2 {
		if !pass(watch.Added, labelled("shop", "checkout", fmt.Sprint("c", i))) {
			t.Fatalf("pod %d refused within the share", i)
		}
	}
	for i := range 5 { // a full share, and unconfigured patients past theirs
		if pass(watch.Added, labelled("shop", "checkout", fmt.Sprint("more", i))) {
			t.Fatal("a pod past its share was admitted")
		}
		pass(watch.Added, labelled("shop", fmt.Sprint("nobody", i), fmt.Sprint("n", i)))
	}
	if !pass(watch.Modified, labelled("shop", "checkout", "c0")) {
		t.Error("an admitted pod's update was dropped")
	}
	for i := range 2 {
		if !pass(watch.Added, labelled("shop", "pay", fmt.Sprint("p", i))) {
			t.Fatal("another patient's share lost room to full ones")
		}
	}
	if pass(watch.Deleted, labelled("shop", "checkout", "more0")) {
		t.Error("the deletion of a pod never admitted was passed on")
	}
	if !pass(watch.Deleted, labelled("shop", "checkout", "c1")) || !pass(watch.Modified, labelled("shop", "checkout", "more1")) {
		t.Error("a deleted pod's place didn't go to the next pod of its share")
	}
	if n := c.Refused.Load(); n != 8 {
		t.Errorf("refused = %d, want 8", n)
	}
	if n := strings.Count(out.String(), "pod cache share full"); n != 2 {
		t.Errorf("logged %d times, want once per full share:\n%s", n, out.String())
	}
	if len(c.pods) > c.total || c.total != 6 {
		t.Errorf("cached %d of total %d", len(c.pods), c.total)
	}
}

// A relist starts the namespace over, keeping the pods cached before.
func TestARelistKeepsThePodsCachedBefore(t *testing.T) {
	c := NewPodCap(2, 1, allowAll, slog.New(slog.DiscardHandler))
	for _, n := range []string{"b", "c"} {
		c.event(watch.Event{Type: watch.Added, Object: labelled("shop", "checkout", n)})
	}
	l := &corev1.PodList{}
	for _, n := range []string{"a", "b", "c"} {
		l.Items = append(l.Items, *labelled("shop", "checkout", n))
	}
	c.list("shop", true, l)
	if len(l.Items) != 2 || l.Items[0].Name != "b" || l.Items[1].Name != "c" {
		t.Errorf("relist kept %v", l.Items)
	}
}

// Through Run: pods past their share report no symptom, and the others do.
func TestRunCachesNoPodPastItsShare(t *testing.T) {
	cs := fake.NewClientset()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	allow := func(patient, ns string) bool { return patient == "checkout" && ns == "shop" }
	c := NewPodCap(2, 2, allow, slog.New(slog.DiscardHandler))
	s := &sink{}
	go func() { _ = Run(ctx, cs, cs, []string{"shop"}, 1, allow, c, s.emit) }()
	time.Sleep(100 * time.Millisecond) // let informers start

	for i := range 4 {
		for _, p := range []*corev1.Pod{crashingPod("shop", "checkout", fmt.Sprint("rs", i)), crashingPod("shop", "nobody", fmt.Sprint("x", i))} {
			if _, err := cs.CoreV1().Pods(p.Namespace).Create(ctx, p, metav1.CreateOptions{}); err != nil {
				t.Fatal(err)
			}
		}
	}
	s.wait(t, 4)
	time.Sleep(300 * time.Millisecond)
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.got) != 4 {
		t.Errorf("symptoms of %d pods, want 4 (2 per share): %+v", len(s.got), s.got)
	}
	if n := c.Refused.Load(); n != 4 {
		t.Errorf("refused = %d, want 4", n)
	}
}
