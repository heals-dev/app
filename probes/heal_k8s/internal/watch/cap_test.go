package watch

import (
	"bytes"
	"context"
	"fmt"
	"log/slog"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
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
	if len(c.objs) > c.total || c.total != 6 {
		t.Errorf("cached %d of total %d", len(c.objs), c.total)
	}
}

// A relist starts the namespace over, keeping the pods cached before.
func TestARelistKeepsThePodsCachedBefore(t *testing.T) {
	c := NewPodCap(2, 1, allowAll, slog.New(slog.DiscardHandler))
	for _, n := range []string{"b", "c"} {
		c.event(watch.Event{Type: watch.Added, Object: labelled("shop", "checkout", n)})
	}
	var page []metav1.Object
	for _, n := range []string{"a", "b", "c"} {
		page = append(page, labelled("shop", "checkout", n))
	}
	if keep := c.list("shop", true, page); fmt.Sprint(keep) != "[false true true]" {
		t.Errorf("relist kept %v", keep)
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
	go func() { _ = Run(ctx, cs, cs, []string{"shop"}, 1, allow, c, nil, s.emit) }()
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

// pageLists makes cs's lists of resource honour Limit and Continue as the
// API server does from etcd (the fake ignores both), records each list's
// options, and calls before(page) before serving each page.
func pageLists(t *testing.T, cs *fake.Clientset, resource string, gvk schema.GroupVersionKind, before func(page int)) *[]metav1.ListOptions {
	var calls []metav1.ListOptions
	gvr := gvk.GroupVersion().WithResource(resource)
	cs.PrependReactor("list", resource, func(a k8stesting.Action) (bool, runtime.Object, error) {
		o := a.(k8stesting.ListActionImpl).GetListOptions()
		calls = append(calls, o)
		before(len(calls) - 1)
		all, err := cs.Tracker().List(gvr, gvk, a.GetNamespace())
		if err != nil {
			return true, nil, err
		}
		sel, err := labels.Parse(o.LabelSelector)
		if err != nil {
			return true, nil, err
		}
		objs, _ := meta.ExtractList(all)
		var matched []runtime.Object
		for _, obj := range objs {
			if m, _ := meta.Accessor(obj); sel.Matches(labels.Set(m.GetLabels())) {
				matched = append(matched, obj)
			}
		}
		from, _ := strconv.Atoi(o.Continue)
		to := len(matched)
		if o.Limit > 0 {
			to = min(to, from+int(o.Limit))
		}
		page := all.DeepCopyObject()
		if err := meta.SetList(page, matched[from:to]); err != nil {
			return true, nil, err
		}
		m, _ := meta.ListAccessor(page)
		m.SetResourceVersion("42")
		if to < len(matched) {
			m.SetContinue(strconv.Itoa(to))
		}
		return true, page, nil
	})
	return &calls
}

func fatPod(name string) *corev1.Pod {
	p := labelled("shop", "checkout", name)
	p.Spec.Containers = []corev1.Container{{Name: "app", Image: "shop/checkout:2",
		Env: []corev1.EnvVar{{Name: "BIG", Value: strings.Repeat("x", 100_000)}}}}
	return p
}

func fatDeployment(name string, labelled bool) *appsv1.Deployment {
	d := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "shop"},
		Spec: appsv1.DeploymentSpec{Template: corev1.PodTemplateSpec{
			Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "app",
				Env: []corev1.EnvVar{{Name: "BIG", Value: strings.Repeat("x", 100_000)}}}}}}}}
	if labelled { // on the template only: the API can't filter it
		d.Spec.Template.Labels = map[string]string{detect.PatientLabel: "checkout"}
	}
	return d
}

func admitted(c *Cap) int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.objs)
}

// A list is never the whole namespace at once: it is paged (ListPage, never
// resourceVersion "0", which the watch cache serves whole), and each page is
// capped and slimmed before the next is fetched. What it returns keeps only
// the objects with a place, slim.
func TestListsArePagedAndEachPageCappedAndSlimmedFirst(t *testing.T) {
	ctx := context.Background()
	reflectorAsks := metav1.ListOptions{ResourceVersion: "0", Limit: 500}

	var objs []runtime.Object
	for i := range 25 {
		objs = append(objs, fatPod(fmt.Sprintf("p%02d", i)))
	}
	for i := range 25 {
		objs = append(objs, fatDeployment(fmt.Sprintf("d%02d", i), i%5 != 0)) // 20 labelled
	}
	cs := fake.NewClientset(objs...)
	pods := NewPodCap(15, 2, allowAll, slog.New(slog.DiscardHandler))
	deps := NewDeploymentCap(15, 2, allowAll, slog.New(slog.DiscardHandler))

	check := func(c *Cap, kept func(page int) int) func(int) {
		return func(page int) {
			if got, want := admitted(c), kept(page); got != want {
				t.Errorf("page %d fetched with %d admitted, want %d: the pages before weren't capped first", page, got, want)
			}
		}
	}
	podCalls := pageLists(t, cs, "pods", corev1.SchemeGroupVersion.WithKind("Pod"),
		check(pods, func(page int) int { return min(15, page*ListPage) }))
	// Deployments: 2 of each page of 10 are unlabelled.
	depCalls := pageLists(t, cs, "deployments", appsv1.SchemeGroupVersion.WithKind("Deployment"),
		check(deps, func(page int) int { return min(15, page*8) }))

	for _, c := range []struct {
		lw    capListWatch
		calls *[]metav1.ListOptions
	}{
		{podListWatch(cs, "shop", pods, stubPod(allowAll)), podCalls},
		{deploymentListWatch(cs, "shop", deps), depCalls},
	} {
		out, err := c.lw.ListWithContext(ctx, reflectorAsks)
		if err != nil {
			t.Fatal(err)
		}
		if n := len(*c.calls); n != 3 {
			t.Errorf("%s: %d list calls, want 3 pages", c.lw.c.kind, n)
		}
		for _, o := range *c.calls {
			if o.Limit != ListPage || o.ResourceVersion != "" || o.ResourceVersionMatch != "" {
				t.Errorf("%s: listed with %+v, want pages of %d from etcd", c.lw.c.kind, o, ListPage)
			}
		}
		items, _ := meta.ExtractList(out)
		m, _ := meta.ListAccessor(out)
		if len(items) != 15 || m.GetResourceVersion() != "42" || m.GetContinue() != "" {
			t.Errorf("%s: kept %d at %q, continue %q; want 15 at 42, whole", c.lw.c.kind, len(items), m.GetResourceVersion(), m.GetContinue())
		}
		if size := len(fmt.Sprint(out)); size > 15*4096 {
			t.Errorf("%s: kept list still %d bytes", c.lw.c.kind, size)
		}
	}
}

// Through Run: deployments past their share report no symptom, deployments
// with no patient label are never cached nor counted, and the others report.
func TestRunCachesNoDeploymentPastItsShare(t *testing.T) {
	stuck := func(name string, labelled bool) *appsv1.Deployment {
		d := fatDeployment(name, labelled)
		d.Status.Conditions = []appsv1.DeploymentCondition{{Type: appsv1.DeploymentProgressing, Reason: "ProgressDeadlineExceeded"}}
		return d
	}
	cs := fake.NewClientset(stuck("listed0", true), stuck("listed1", true), stuck("listed2", true), stuck("nolabel0", false))
	pageLists(t, cs, "deployments", appsv1.SchemeGroupVersion.WithKind("Deployment"), func(int) {})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	allow := func(patient, ns string) bool { return patient == "checkout" && ns == "shop" }
	c := NewDeploymentCap(2, 2, allow, slog.New(slog.DiscardHandler))
	s := &sink{}
	go func() { _ = Run(ctx, cs, cs, []string{"shop"}, 1, allow, nil, c, s.emit) }()
	s.wait(t, 2)

	for _, d := range []*appsv1.Deployment{stuck("watched0", true), stuck("watched1", true), stuck("nolabel1", false)} {
		if _, err := cs.AppsV1().Deployments("shop").Create(ctx, d, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	time.Sleep(500 * time.Millisecond)
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.got) != 2 {
		t.Errorf("symptoms of %d deployments, want 2 (the share): %+v", len(s.got), s.got)
	}
	if n := c.Refused.Load(); n != 3 {
		t.Errorf("refused = %d, want 3 (unlabelled ones are dropped, not counted)", n)
	}
	if n := admitted(c); n != 2 {
		t.Errorf("%d deployments cached, want 2", n)
	}
}
