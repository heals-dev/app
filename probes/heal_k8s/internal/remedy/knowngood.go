package remedy

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"
)

// KnownGoodAnnotation marks a deployment's ReplicaSet whose pods all ran
// Ready for StableFor: a revision known to work. rollback_rollout returns
// only to such a revision, and never rolls back from one: a revision that
// ran stable and fails now fails for another reason (a dependency, load,
// data), which a rollback doesn't treat.
const KnownGoodAnnotation = "heals.dev/known-good"

// DefaultStableFor is how long every pod of a revision must have been Ready
// before it is marked known good.
const DefaultStableFor = 5 * time.Minute

// KnownGood marks the current revision of each patient deployment known
// good once it has run stable (KnownGoodAnnotation). It needs patch on
// ReplicaSets in the patients' namespaces.
type KnownGood struct {
	CS         kubernetes.Interface
	Namespaces []string
	StableFor  time.Duration
	Every      time.Duration
	Log        *slog.Logger
}

// Run marks every Every until ctx ends.
func (k KnownGood) Run(ctx context.Context) {
	every := k.Every
	if every <= 0 {
		every = 30 * time.Second
	}
	t := time.NewTicker(every)
	defer t.Stop()
	configs := &KnownGoodConfigs{CS: k.CS, Namespaces: k.Namespaces, StableFor: k.StableFor}
	configsOn := true
	for {
		if configsOn {
			n, forbidden, errs := configs.Mark(ctx, time.Now())
			for _, err := range errs {
				k.warn("known-good configmaps", "err", err)
			}
			if n > 0 && k.Log != nil {
				k.Log.Info("configmaps known good", "marked", n)
			}
			if forbidden {
				// Without patch on ConfigMaps revert_configmap has nothing
				// to revert to; revisions are still marked.
				k.warn("can't keep known-good configmaps (no patch on configmaps): revert_configmap will refuse")
				configsOn = false
			}
		}
		if _, forbidden := k.mark(ctx, time.Now()); forbidden {
			// Without patch on ReplicaSets (heal-k8s only watching, or
			// remedies not bound) nothing is marked, and rollback_rollout
			// refuses for want of a revision known to work.
			k.warn("can't mark revisions known good (no patch on replicasets): rollback_rollout will refuse; stopped")
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// Mark looks at each patient deployment once and marks the ReplicaSets that
// ran stable; it returns how many it marked.
func (k KnownGood) Mark(ctx context.Context, now time.Time) int {
	n, _ := k.mark(ctx, now)
	return n
}

func (k KnownGood) mark(ctx context.Context, now time.Time) (int, bool) {
	stable := k.StableFor
	if stable <= 0 {
		stable = DefaultStableFor
	}
	marked := 0
	for _, ns := range k.Namespaces {
		deps, err := k.CS.AppsV1().Deployments(ns).List(ctx, metav1.ListOptions{LabelSelector: PatientLabel, Limit: maxReplicaSets})
		if err != nil {
			k.warn("listing deployments for known-good revisions", "namespace", ns, "err", err)
			continue
		}
		for i := range deps.Items {
			d := &deps.Items[i]
			rs, ok, err := stableRevision(ctx, k.CS, d, now, stable)
			if err != nil {
				k.warn("checking a revision", "deployment", d.Namespace+"/"+d.Name, "err", err)
				continue
			}
			if !ok || rs.Annotations[KnownGoodAnnotation] != "" {
				continue
			}
			patch, _ := json.Marshal(map[string]any{"metadata": map[string]any{"annotations": map[string]string{
				KnownGoodAnnotation: now.UTC().Format(time.RFC3339)}}})
			if _, err := k.CS.AppsV1().ReplicaSets(ns).Patch(ctx, rs.Name, types.MergePatchType, patch, metav1.PatchOptions{}); err != nil {
				if apierrors.IsForbidden(err) {
					return marked, true
				}
				k.warn("marking a revision known good", "replicaset", ns+"/"+rs.Name, "err", err)
				continue
			}
			marked++
			if k.Log != nil {
				k.Log.Info("revision known good", "deployment", d.Namespace+"/"+d.Name, "replicaset", rs.Name,
					"revision", rs.Annotations[revisionAnnotation], "stable_for", stable.String())
			}
		}
	}
	return marked, false
}

func (k KnownGood) warn(msg string, args ...any) {
	if k.Log != nil {
		k.Log.Warn(msg, args...)
	}
}

// stableRevision is the deployment's current ReplicaSet when the rollout is
// complete and every one of its pods has been Ready for at least stable.
func stableRevision(ctx context.Context, cs kubernetes.Interface, d *appsv1.Deployment, now time.Time, stable time.Duration) (*appsv1.ReplicaSet, bool, error) {
	want := int32(1)
	if d.Spec.Replicas != nil {
		want = *d.Spec.Replicas
	}
	st := d.Status
	if want < 1 || d.Spec.Paused || st.ObservedGeneration < d.Generation ||
		st.Replicas != want || st.UpdatedReplicas != want || st.ReadyReplicas != want || st.AvailableReplicas != want {
		return nil, false, nil
	}
	rs, err := currentReplicaSet(ctx, cs, d)
	if err != nil || rs == nil {
		return nil, false, err
	}
	selector, err := metav1.LabelSelectorAsSelector(rs.Spec.Selector)
	if err != nil || rs.Spec.Selector == nil || selector.Empty() {
		return nil, false, nil
	}
	pods, err := cs.CoreV1().Pods(d.Namespace).List(ctx, metav1.ListOptions{LabelSelector: selector.String(), Limit: maxPods})
	if err != nil {
		return nil, false, err
	}
	n := int32(0)
	for i := range pods.Items {
		p := &pods.Items[i]
		if !metav1.IsControlledBy(p, rs) || p.DeletionTimestamp != nil {
			continue
		}
		since, ready := readySince(p)
		if !ready || now.Sub(since) < stable {
			return nil, false, nil
		}
		n++
	}
	return rs, n == want, nil
}

// currentReplicaSet is the ReplicaSet of the deployment's current revision,
// with the deployment's template; nil when there isn't one.
func currentReplicaSet(ctx context.Context, cs kubernetes.Interface, d *appsv1.Deployment) (*appsv1.ReplicaSet, error) {
	selector, err := metav1.LabelSelectorAsSelector(d.Spec.Selector)
	if err != nil || d.Spec.Selector == nil || selector.Empty() {
		return nil, nil
	}
	sets, err := cs.AppsV1().ReplicaSets(d.Namespace).List(ctx, metav1.ListOptions{LabelSelector: selector.String(), Limit: maxReplicaSets})
	if err != nil {
		return nil, err
	}
	current := revision(d.Annotations)
	for i := range sets.Items {
		rs := &sets.Items[i]
		if metav1.IsControlledBy(rs, d) && current > 0 && revision(rs.Annotations) == current && sameTemplate(d.Spec.Template, rs.Spec.Template) {
			return rs, nil
		}
	}
	return nil, nil
}

// readySince is when the pod last became Ready, if it is.
func readySince(p *corev1.Pod) (time.Time, bool) {
	for _, c := range p.Status.Conditions {
		if c.Type == corev1.PodReady {
			return c.LastTransitionTime.Time, c.Status == corev1.ConditionTrue && !c.LastTransitionTime.IsZero()
		}
	}
	return time.Time{}, false
}

// knownGoodSince is the time a ReplicaSet was marked known good, or "".
func knownGoodSince(rs *appsv1.ReplicaSet) string { return rs.Annotations[KnownGoodAnnotation] }

func refuseKnownGood(d *appsv1.Deployment, rs *appsv1.ReplicaSet) error {
	return fmt.Errorf("deployment %s/%s: its current revision %s ran stable (known good since %s), so it fails now for another reason than the deploy (a dependency, load, data); not rolled back",
		d.Namespace, d.Name, rs.Annotations[revisionAnnotation], knownGoodSince(rs))
}
