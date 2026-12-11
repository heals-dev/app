package remedy

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"time"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

const revisionAnnotation = "deployment.kubernetes.io/revision"

// maxReplicaSets bounds the ReplicaSets listed to find a previous revision.
// A deployment keeps revisionHistoryLimit (10 by default) of them; more that
// match its selector means something else made them, and nothing is guessed.
const maxReplicaSets = 100

// RollbackRollout returns a deployment to its previous revision, like
// `kubectl rollout undo`. The usual fix for a crash loop after a bad deploy.
// Reversible: the undo puts the template it replaced back.
type RollbackRollout struct {
	cs kubernetes.Interface
	ps patients.Set
}

func (r *RollbackRollout) Describe() *healsv1.RemedyDescriptor {
	return descriptor("rollback_rollout", 2, healsv1.Reversibility_REVERSIBILITY_REVERSIBLE,
		"Return a deployment to its previous revision.")
}

func (r *RollbackRollout) Validate(ctx context.Context, patient string, params map[string]any) (Target, error) {
	d, err := deployment(ctx, r.cs, r.ps, patient, params)
	if err != nil {
		return Target{}, err
	}
	if _, err := previous(ctx, r.cs, d); err != nil {
		return Target{}, err
	}
	return Target{Namespace: d.Namespace, Name: d.Name}, nil
}

func (r *RollbackRollout) Apply(ctx context.Context, t Target) (Undo, error) {
	d, err := r.cs.AppsV1().Deployments(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	prev, err := previous(ctx, r.cs, d)
	if err != nil {
		return nil, err
	}
	replaced := *d.Spec.Template.DeepCopy()
	d.Spec.Template = prev
	if _, err := r.cs.AppsV1().Deployments(t.Namespace).Update(ctx, d, metav1.UpdateOptions{}); err != nil {
		return nil, err
	}
	return templateUndo{t, replaced}, nil
}

func (r *RollbackRollout) Rollback(ctx context.Context, u Undo) error {
	undo, ok := u.(templateUndo)
	if !ok {
		return errors.New("not a rollback_rollout undo")
	}
	d, err := r.cs.AppsV1().Deployments(undo.t.Namespace).Get(ctx, undo.t.Name, metav1.GetOptions{})
	if err != nil {
		return err
	}
	d.Spec.Template = undo.template
	_, err = r.cs.AppsV1().Deployments(undo.t.Namespace).Update(ctx, d, metav1.UpdateOptions{})
	return err
}

type templateUndo struct {
	t        Target
	template corev1.PodTemplateSpec
}

// previous is the pod template of the newest revision older than the one the
// deployment runs now. Only the ReplicaSets the deployment's selector matches
// are listed, at most maxReplicaSets of them.
func previous(ctx context.Context, cs kubernetes.Interface, d *appsv1.Deployment) (corev1.PodTemplateSpec, error) {
	selector, err := metav1.LabelSelectorAsSelector(d.Spec.Selector)
	if err != nil || d.Spec.Selector == nil || selector.Empty() {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s has no usable selector", d.Namespace, d.Name)
	}
	sets, err := cs.AppsV1().ReplicaSets(d.Namespace).List(ctx, metav1.ListOptions{
		LabelSelector: selector.String(), Limit: maxReplicaSets,
	})
	if err != nil {
		return corev1.PodTemplateSpec{}, err
	}
	if sets.Continue != "" || len(sets.Items) > maxReplicaSets {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s: more than %d ReplicaSets match its selector", d.Namespace, d.Name, maxReplicaSets)
	}
	current := revision(d.Annotations)
	type rev struct {
		n   int
		set appsv1.ReplicaSet
	}
	var older []rev
	for _, rs := range sets.Items {
		if !metav1.IsControlledBy(&rs, d) {
			continue
		}
		if n := revision(rs.Annotations); n > 0 && n < current {
			older = append(older, rev{n, rs})
		}
	}
	if len(older) == 0 {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s has no previous revision", d.Namespace, d.Name)
	}
	sort.Slice(older, func(i, j int) bool { return older[i].n > older[j].n })
	tmpl := *older[0].set.Spec.Template.DeepCopy()
	delete(tmpl.Labels, appsv1.DefaultDeploymentUniqueLabelKey)
	return tmpl, nil
}

func revision(annotations map[string]string) int {
	n, _ := strconv.Atoi(annotations[revisionAnnotation])
	return n
}

// RestartRollout restarts every pod of a deployment, like
// `kubectl rollout restart`. Forward-only: the old pods are gone.
type RestartRollout struct {
	cs kubernetes.Interface
	ps patients.Set
}

func (r *RestartRollout) Describe() *healsv1.RemedyDescriptor {
	return descriptor("restart_rollout", 1, healsv1.Reversibility_REVERSIBILITY_FORWARD_ONLY,
		"Restart every pod of a deployment.")
}

func (r *RestartRollout) Validate(ctx context.Context, patient string, params map[string]any) (Target, error) {
	d, err := deployment(ctx, r.cs, r.ps, patient, params)
	if err != nil {
		return Target{}, err
	}
	return Target{Namespace: d.Namespace, Name: d.Name}, nil
}

func (r *RestartRollout) Apply(ctx context.Context, t Target) (Undo, error) {
	d, err := r.cs.AppsV1().Deployments(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	if d.Spec.Template.Annotations == nil {
		d.Spec.Template.Annotations = map[string]string{}
	}
	d.Spec.Template.Annotations["heals.dev/restartedAt"] = time.Now().UTC().Format(time.RFC3339)
	_, err = r.cs.AppsV1().Deployments(t.Namespace).Update(ctx, d, metav1.UpdateOptions{})
	return nil, err
}

func (r *RestartRollout) Rollback(context.Context, Undo) error { return ErrForwardOnly }
