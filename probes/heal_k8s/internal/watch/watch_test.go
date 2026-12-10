package watch

import (
	"context"
	"sync"
	"testing"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

type sink struct {
	mu  sync.Mutex
	got []detect.Symptom
}

func (s *sink) emit(sym detect.Symptom) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.got = append(s.got, sym)
}

func (s *sink) wait(t *testing.T, n int) []detect.Symptom {
	t.Helper()
	for i := 0; i < 250; i++ {
		s.mu.Lock()
		if len(s.got) >= n {
			out := append([]detect.Symptom(nil), s.got...)
			s.mu.Unlock()
			return out
		}
		s.mu.Unlock()
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("want %d symptoms, got %d", n, len(s.got))
	return nil
}

func TestInformersTurnChangesIntoSymptoms(t *testing.T) {
	cs := fake.NewClientset()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	s := &sink{}
	done := make(chan error, 1)
	go func() { done <- Run(ctx, cs, "shop", s.emit) }()

	labels := map[string]string{detect.PatientLabel: "checkout"}
	pod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-1", Namespace: "shop", Labels: labels},
		Status: corev1.PodStatus{Phase: corev1.PodRunning, ContainerStatuses: []corev1.ContainerStatus{
			{Name: "app", State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "CrashLoopBackOff"}}},
		}},
	}
	time.Sleep(100 * time.Millisecond) // let informers start
	if _, err := cs.CoreV1().Pods("shop").Create(ctx, pod, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	got := s.wait(t, 1)
	if got[0].Kind != "crash" || got[0].Reason != "CrashLoopBackOff" || got[0].Source != "pod/checkout-1" {
		t.Errorf("add: %+v", got[0])
	}

	pod.Status.ContainerStatuses[0].RestartCount = 1
	if _, err := cs.CoreV1().Pods("shop").UpdateStatus(ctx, pod, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	got = s.wait(t, 2)
	if got[1].Kind != "crash" || got[1].Reason != "Restarted" {
		t.Errorf("update: %+v", got[1])
	}

	dep := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "checkout", Namespace: "shop", Labels: labels}}
	if _, err := cs.AppsV1().Deployments("shop").Create(ctx, dep, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	dep.Status.Conditions = []appsv1.DeploymentCondition{{Type: appsv1.DeploymentProgressing, Reason: "ProgressDeadlineExceeded"}}
	if _, err := cs.AppsV1().Deployments("shop").UpdateStatus(ctx, dep, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	got = s.wait(t, 3)
	if got[2].Subject != "rollout" {
		t.Errorf("rollout: %+v", got[2])
	}

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Errorf("Run: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Run did not stop")
	}
}
