package remedy

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

const (
	revisionAnnotation = "deployment.kubernetes.io/revision"
	// historyAnnotation lists the earlier revision numbers of a ReplicaSet
	// the deployment controller took up again: a deploy of a template seen
	// before reuses its old ReplicaSet, made back then.
	historyAnnotation = "deployment.kubernetes.io/revision-history"
)

// NoRollbackAnnotation, set to "true" on a deployment or on its pod
// template, keeps rollback_rollout from returning it to an older revision.
// On the template it marks the revision itself, for example a security fix:
// a crash that a client can provoke must not bring back the revision it
// replaced.
const NoRollbackAnnotation = "heals.dev/no-rollback"

// maxReplicaSets bounds the ReplicaSets listed to find a previous revision.
// A deployment keeps revisionHistoryLimit (10 by default) of them; more that
// match its selector means something else made them, and nothing is guessed.
const maxReplicaSets = 100

// RollbackRollout returns a deployment to its previous revision, like
// `kubectl rollout undo`. The usual fix for a crash loop after a bad deploy,
// so only after one: the revision it runs must have been rolled out within
// params.rollout_within_minutes (default 60, at most 1440). A crash loop in
// a deployment that has run its revision for longer is not the deploy's
// fault, and rolling it back would downgrade it for whoever can crash it.
// Reversible: the undo puts the template it replaced back, unless the
// template changed again since. Neither ever brings back a template that a
// deployment isolation would not hold (staysIsolable), nor changes the
// template of a deployment isolated now (notIsolated).
type RollbackRollout struct {
	cs kubernetes.Interface
	ps patients.Set
}

// DefaultRolloutWindow is how recent a rollout must be for rollback_rollout
// when params don't say; MaxRolloutWindow bounds what params may say.
const (
	DefaultRolloutWindow = time.Hour
	MaxRolloutWindow     = 24 * time.Hour
)

func (r *RollbackRollout) Describe() *healsv1.RemedyDescriptor {
	return descriptor("rollback_rollout", 2, healsv1.Reversibility_REVERSIBILITY_REVERSIBLE,
		"Return a deployment to its last revision known to work, after a recent rollout of one that never ran stable.")
}

func (r *RollbackRollout) Validate(ctx context.Context, patient string, params map[string]any) (Target, error) {
	window := DefaultRolloutWindow
	if v, ok := params["rollout_within_minutes"]; ok && v != nil {
		m, isNum := v.(float64)
		if !isNum || m != float64(int(m)) || m < 1 || time.Duration(m)*time.Minute > MaxRolloutWindow {
			return Target{}, fmt.Errorf("rollout_within_minutes must be a whole number from 1 to %d", int(MaxRolloutWindow/time.Minute))
		}
		window = time.Duration(m) * time.Minute
	}
	d, err := deployment(ctx, r.cs, r.ps, patient, params)
	if err != nil {
		return Target{}, err
	}
	if _, err := previous(ctx, r.cs, d, window); err != nil {
		return Target{}, err
	}
	return targetOf(d, patient, map[string]any{"window": window}), nil
}

func (r *RollbackRollout) Apply(ctx context.Context, t Target) (Undo, error) {
	window, ok := t.Params["window"].(time.Duration)
	if !ok {
		return nil, errors.New("not a rollback_rollout target")
	}
	d, err := r.cs.AppsV1().Deployments(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	if err := same("deployment", d, t); err != nil {
		return nil, err
	}
	prev, err := previous(ctx, r.cs, d, window)
	if err != nil {
		return nil, err
	}
	replaced := *d.Spec.Template.DeepCopy()
	d.Spec.Template = prev
	updated, err := r.cs.AppsV1().Deployments(t.Namespace).Update(ctx, d, metav1.UpdateOptions{})
	if err != nil {
		return nil, err
	}
	return templateUndo{t, replaced, *updated.Spec.Template.DeepCopy()}, nil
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
	if err := same("deployment", d, undo.t); err != nil {
		return err
	}
	// A deploy since then is someone's newer intent: it stays.
	if !equality.Semantic.DeepEqual(d.Spec.Template, undo.set) {
		return fmt.Errorf("deployment %s/%s was changed since the rollback; not undone", undo.t.Namespace, undo.t.Name)
	}
	// The deployment may have been isolated since the rollback.
	if err := notIsolated(ctx, r.cs, d); err != nil {
		return err
	}
	if err := staysIsolable(d, d.Spec.Template, undo.template); err != nil {
		return err
	}
	d.Spec.Template = undo.template
	_, err = r.cs.AppsV1().Deployments(undo.t.Namespace).Update(ctx, d, metav1.UpdateOptions{})
	return err
}

type templateUndo struct {
	t        Target
	template corev1.PodTemplateSpec // replaced, put back by the undo
	set      corev1.PodTemplateSpec // as Apply left it
}

// previous is the pod template of the newest revision older than the one the
// deployment runs now, which must have been rolled out within window
// (rolledOutAt). Only the ReplicaSets the deployment's
// selector matches are listed, at most maxReplicaSets of them.
func previous(ctx context.Context, cs kubernetes.Interface, d *appsv1.Deployment, window time.Duration) (corev1.PodTemplateSpec, error) {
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
	if d.Annotations[NoRollbackAnnotation] == "true" || d.Spec.Template.Annotations[NoRollbackAnnotation] == "true" {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s is marked %s; not rolled back", d.Namespace, d.Name, NoRollbackAnnotation)
	}
	// Like `kubectl rollout undo`, a paused deployment is not rolled back,
	// nor one whose spec its controller hasn't seen yet: the revision
	// annotation would not name the template in the spec, and an owner's
	// pending change would be overwritten.
	if d.Spec.Paused {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s is paused; not rolled back", d.Namespace, d.Name)
	}
	if d.Status.ObservedGeneration < d.Generation {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s has a change not rolled out yet; not rolled back", d.Namespace, d.Name)
	}
	if err := notIsolated(ctx, cs, d); err != nil {
		return corev1.PodTemplateSpec{}, err
	}
	current := revision(d.Annotations)
	type rev struct {
		n   int
		set appsv1.ReplicaSet
	}
	var older []rev
	var now *appsv1.ReplicaSet
	for i, rs := range sets.Items {
		if !metav1.IsControlledBy(&rs, d) {
			continue
		}
		n := revision(rs.Annotations)
		if n > 0 && n < current {
			older = append(older, rev{n, rs})
		}
		if n > 0 && n == current {
			now = &sets.Items[i]
		}
	}
	if now == nil {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s: no rollout within the last %s, so a crash loop isn't the deploy's; not rolled back", d.Namespace, d.Name, window)
	}
	at, err := rolledOutAt(ctx, cs, d, now)
	if err != nil {
		return corev1.PodTemplateSpec{}, err
	}
	if time.Since(at) > window {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s: no rollout within the last %s, so a crash loop isn't the deploy's; not rolled back", d.Namespace, d.Name, window)
	}
	if !sameTemplate(d.Spec.Template, now.Spec.Template) {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s has a template not rolled out yet; not rolled back", d.Namespace, d.Name)
	}
	// A revision that ran stable and fails now fails for another reason.
	if knownGoodSince(now) != "" {
		return corev1.PodTemplateSpec{}, refuseKnownGood(d, now)
	}
	if len(older) == 0 {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s has no previous revision", d.Namespace, d.Name)
	}
	// Only back to a revision known to work: never to one rolled away
	// from before it ever ran stable.
	var good []rev
	for _, o := range older {
		if knownGoodSince(&o.set) != "" {
			good = append(good, o)
		}
	}
	if len(good) == 0 {
		return corev1.PodTemplateSpec{}, fmt.Errorf("deployment %s/%s has no earlier revision known to work (heal-k8s marks a revision %s once all its pods ran Ready for %s); not rolled back",
			d.Namespace, d.Name, KnownGoodAnnotation, DefaultStableFor)
	}
	older = good
	sort.Slice(older, func(i, j int) bool { return older[i].n > older[j].n })
	tmpl := *older[0].set.Spec.Template.DeepCopy()
	delete(tmpl.Labels, appsv1.DefaultDeploymentUniqueLabelKey)
	if err := staysIsolable(d, d.Spec.Template, tmpl); err != nil {
		return corev1.PodTemplateSpec{}, err
	}
	return tmpl, nil
}

// rolledOutAt is when the deployment's current revision (its ReplicaSet rs)
// was rolled out: when rs was made, unless rs was made for an earlier
// revision and taken up again (a template deployed before, deployed again).
// Then it is when that rollout completed, if it did (the Progressing
// condition names rs as available); while it hasn't (a crash loop; the
// condition still names the ReplicaSet before), when the
// oldest pod rs runs now was made, the start of this rollout. A revision
// that completed long ago stays long ago, however its pods were replaced
// since.
func rolledOutAt(ctx context.Context, cs kubernetes.Interface, d *appsv1.Deployment, rs *appsv1.ReplicaSet) (time.Time, error) {
	if rs.Annotations[historyAnnotation] == "" {
		return rs.CreationTimestamp.Time, nil
	}
	// A condition that names another ReplicaSet is an earlier rollout's:
	// the controller leaves it so while this one hasn't completed.
	for _, c := range d.Status.Conditions {
		if c.Type == appsv1.DeploymentProgressing && c.Reason == "NewReplicaSetAvailable" &&
			strings.Contains(c.Message, `"`+rs.Name+`"`) && !c.LastUpdateTime.IsZero() {
			return c.LastUpdateTime.Time, nil
		}
	}
	selector, err := metav1.LabelSelectorAsSelector(rs.Spec.Selector)
	if err != nil || rs.Spec.Selector == nil || selector.Empty() {
		return rs.CreationTimestamp.Time, nil
	}
	pods, err := cs.CoreV1().Pods(d.Namespace).List(ctx, metav1.ListOptions{LabelSelector: selector.String(), Limit: maxPods})
	if err != nil {
		return time.Time{}, err
	}
	var first time.Time
	for _, p := range pods.Items {
		if !metav1.IsControlledBy(&p, rs) || p.DeletionTimestamp != nil {
			continue
		}
		if first.IsZero() || p.CreationTimestamp.Time.Before(first) {
			first = p.CreationTimestamp.Time
		}
	}
	if first.IsZero() || pods.Continue != "" {
		return rs.CreationTimestamp.Time, nil
	}
	return first, nil
}

// notIsolated refuses to change the template of a deployment that an
// isolate_workload policy (of any patient) isolates now. The template put
// back may carry pod labels that another policy in the namespace opens, and
// policies add up: the isolation would no longer hold while still recorded
// as in place. Undo the isolation first.
func notIsolated(ctx context.Context, cs kubernetes.Interface, d *appsv1.Deployment) error {
	policy, err := isolatedBy(ctx, cs, d.Namespace, "", "deployment/"+d.Name)
	if err != nil {
		return err
	}
	if policy != "" {
		return fmt.Errorf("deployment %s/%s is isolated by networkpolicy %s/%s; not rolled back while it is", d.Namespace, d.Name, d.Namespace, policy)
	}
	return nil
}

// staysIsolable refuses to replace a deployment's template (from) with one
// (to) whose pods an isolate_workload policy of the deployment would no
// longer hold: one without the heals.dev/patient label the current template
// carries, or on the host network when the current one isn't. An isolation
// in place could otherwise be undone by a rollback while it is still
// recorded as in place. A deployment whose current pods lack the label or
// use the host network can't be isolated, so it changes nothing there.
func staysIsolable(d *appsv1.Deployment, from, to corev1.PodTemplateSpec) error {
	patient := d.Labels[PatientLabel]
	if from.Labels[PatientLabel] == patient && to.Labels[PatientLabel] != patient {
		return fmt.Errorf("deployment %s/%s: that template's pods aren't labelled %s=%s, so an isolation of the deployment would not hold them; not rolled back", d.Namespace, d.Name, PatientLabel, patient)
	}
	if !from.Spec.HostNetwork && to.Spec.HostNetwork {
		return fmt.Errorf("deployment %s/%s: that template uses the host network, which an isolation of the deployment would not hold; not rolled back", d.Namespace, d.Name)
	}
	return nil
}

// sameTemplate compares two pod templates ignoring the pod-template-hash
// label, as the deployment controller does.
func sameTemplate(a, b corev1.PodTemplateSpec) bool {
	a, b = *a.DeepCopy(), *b.DeepCopy()
	delete(a.Labels, appsv1.DefaultDeploymentUniqueLabelKey)
	delete(b.Labels, appsv1.DefaultDeploymentUniqueLabelKey)
	return equality.Semantic.DeepEqual(a, b)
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
	return targetOf(d, patient, nil), nil
}

func (r *RestartRollout) Apply(ctx context.Context, t Target) (Undo, error) {
	d, err := r.cs.AppsV1().Deployments(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	if err := same("deployment", d, t); err != nil {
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
