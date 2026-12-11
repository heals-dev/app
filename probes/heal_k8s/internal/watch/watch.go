// Package watch runs Kubernetes informers for pods and deployments and passes
// every symptom detect finds to emit.
package watch

import (
	"context"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/informers"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/cache"
)

// Run watches until ctx is done. namespace "" means all namespaces. Pods are
// filtered server-side by the patient label; deployments may carry it on
// their pod template only, so they are filtered in detect.
func Run(ctx context.Context, cs kubernetes.Interface, namespace string, emit func(detect.Symptom)) error {
	now := time.Now

	pods := informers.NewSharedInformerFactoryWithOptions(cs, 0,
		informers.WithNamespace(namespace),
		informers.WithTweakListOptions(func(o *metav1.ListOptions) { o.LabelSelector = detect.PatientLabel }),
	).Core().V1().Pods().Informer()

	deps := informers.NewSharedInformerFactoryWithOptions(cs, 0, informers.WithNamespace(namespace)).
		Apps().V1().Deployments().Informer()

	owners := APIOwners{Ctx: ctx, Client: cs}

	send := func(symptoms []detect.Symptom) {
		for _, s := range symptoms {
			emit(s)
		}
	}

	if _, err := pods.AddEventHandler(cache.ResourceEventHandlerFuncs{
		AddFunc: func(obj any) {
			if p, ok := obj.(*corev1.Pod); ok {
				send(detect.PodSymptoms(nil, p, owners, now()))
			}
		},
		UpdateFunc: func(oldObj, newObj any) {
			o, ok1 := oldObj.(*corev1.Pod)
			n, ok2 := newObj.(*corev1.Pod)
			if ok1 && ok2 {
				send(detect.PodSymptoms(o, n, owners, now()))
			}
		},
	}); err != nil {
		return err
	}

	if _, err := deps.AddEventHandler(cache.ResourceEventHandlerFuncs{
		AddFunc: func(obj any) {
			if d, ok := obj.(*appsv1.Deployment); ok {
				send(detect.DeploymentSymptoms(nil, d, now()))
			}
		},
		UpdateFunc: func(oldObj, newObj any) {
			o, ok1 := oldObj.(*appsv1.Deployment)
			n, ok2 := newObj.(*appsv1.Deployment)
			if ok1 && ok2 {
				send(detect.DeploymentSymptoms(o, n, now()))
			}
		},
	}); err != nil {
		return err
	}

	go pods.Run(ctx.Done())
	go deps.Run(ctx.Done())
	cache.WaitForCacheSync(ctx.Done(), pods.HasSynced, deps.HasSynced)
	<-ctx.Done()
	return nil
}

// APIOwners reads a pod's controller chain from the API server (detect.Owners).
// It needs get on replicasets, deployments, statefulsets and daemonsets in the
// watched namespaces. A lookup that fails counts as "not there".
type APIOwners struct {
	Ctx    context.Context
	Client kubernetes.Interface
}

const ownerLookup = 5 * time.Second

func (o APIOwners) ReplicaSet(ns, name string) (*appsv1.ReplicaSet, bool) {
	ctx, cancel := context.WithTimeout(o.Ctx, ownerLookup)
	defer cancel()
	v, err := o.Client.AppsV1().ReplicaSets(ns).Get(ctx, name, metav1.GetOptions{})
	return v, err == nil
}

func (o APIOwners) Deployment(ns, name string) (*appsv1.Deployment, bool) {
	ctx, cancel := context.WithTimeout(o.Ctx, ownerLookup)
	defer cancel()
	v, err := o.Client.AppsV1().Deployments(ns).Get(ctx, name, metav1.GetOptions{})
	return v, err == nil
}

func (o APIOwners) StatefulSet(ns, name string) (*appsv1.StatefulSet, bool) {
	ctx, cancel := context.WithTimeout(o.Ctx, ownerLookup)
	defer cancel()
	v, err := o.Client.AppsV1().StatefulSets(ns).Get(ctx, name, metav1.GetOptions{})
	return v, err == nil
}

func (o APIOwners) DaemonSet(ns, name string) (*appsv1.DaemonSet, bool) {
	ctx, cancel := context.WithTimeout(o.Ctx, ownerLookup)
	defer cancel()
	v, err := o.Client.AppsV1().DaemonSets(ns).Get(ctx, name, metav1.GetOptions{})
	return v, err == nil
}
