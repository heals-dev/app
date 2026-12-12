package remedy

import (
	"context"
	"fmt"
	"sort"
	"strings"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

// What quarantine_pod puts on the pod it quarantines.
const (
	// QuarantineLabel marks a quarantined pod; the value is the
	// quarantine's random id.
	QuarantineLabel = "heals.dev/quarantined"
	// QuarantinedLabelsAnnotation holds the labels taken off, as JSON: the
	// record a person needs to put the pod back.
	QuarantinedLabelsAnnotation = "heals.dev/quarantined-labels"
	maxServices                 = 500 // services listed per namespace
	quarantineNoteBytes         = 900
)

// QuarantinePod takes a pod out of its Services and its ReplicaSet while it
// keeps running for forensics: it removes the labels their selectors select
// it by, so the Services' endpoints drop it and the ReplicaSet lets it go and
// starts a replacement. The patient label, and every heals.dev/ label (a pod
// isolation's included), stay.
//
// Params: workload ("pod/<name>"), namespace (optional).
//
// It refuses, before changing anything:
//   - a pod not labelled for the patient in one of its namespaces, being
//     deleted, or quarantined already;
//   - a pod whose controller is not a ReplicaSet (a StatefulSet would make a
//     new pod under the same name, a DaemonSet or Job none to replace it),
//     or a ReplicaSet whose selector has match expressions;
//   - a pod that no Service or ReplicaSet selects (nothing to take it out
//     of), or one selected by the patient label or a heals.dev/ label;
//   - a change of labels that would take the pod out of the hold of a
//     NetworkPolicy (a direction governed now and not after: that direction
//     would be open) or bring it under one it isn't under now. Policies add
//     up, so either could open what is closed now. Isolate the pod itself
//     first (isolate_workload or deny_egress with pod/<name>): those select
//     it by labels that stay.
//
// Forward-only: the healer never undoes it. Putting the labels back would
// return a pod that may be compromised to its Service, and the ReplicaSet
// would adopt it and delete a surplus pod, perhaps the replacement or the
// pod kept for forensics. The undo is written down instead, in the same
// write that quarantines the pod: the labels taken off, as JSON, in the
// annotation heals.dev/quarantined-labels, and in the result's detail. The
// pod's spec and labels from before are in the evidence a security
// treatment captures first. A person who decides to return it puts the
// labels back and removes heals.dev/quarantined.
type QuarantinePod struct {
	cs kubernetes.Interface
	ps patients.Set
}

func (r *QuarantinePod) Describe() *healsv1.RemedyDescriptor {
	return descriptor("quarantine_pod", 3, healsv1.Reversibility_REVERSIBILITY_FORWARD_ONLY,
		"Take a pod out of its Services and ReplicaSet by removing the labels they select it by; it keeps running for forensics "+
			"and its ReplicaSet starts a replacement. Forward-only: the labels taken off are recorded on the pod.")
}

func (r *QuarantinePod) Validate(ctx context.Context, patient string, params map[string]any) (Target, error) {
	workload, _ := params["workload"].(string)
	kind, name, ok := strings.Cut(workload, "/")
	if !ok || kind != "pod" || name == "" {
		return Target{}, fmt.Errorf("workload must be pod/<name>, got %q", workload)
	}
	ns, err := namespace(r.ps, patient, params)
	if err != nil {
		return Target{}, err
	}
	p, err := r.cs.CoreV1().Pods(ns).Get(ctx, name, metav1.GetOptions{})
	if err != nil || p.Labels[PatientLabel] != patient || p.Namespace != ns {
		return Target{}, fmt.Errorf("no pod %s/%s labelled %s=%s", ns, name, PatientLabel, patient)
	}
	remove, err := r.plan(ctx, p)
	if err != nil {
		return Target{}, err
	}
	return targetOf(p, patient, map[string]any{"remove": remove}), nil
}

func (r *QuarantinePod) Apply(ctx context.Context, t Target) (Undo, error) {
	planned, _ := t.Params["remove"].([]string)
	p, err := r.cs.CoreV1().Pods(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	if err := same("pod", p, t); err != nil {
		return nil, err
	}
	// Checked again just before the change: a Service, ReplicaSet or
	// policy may have come or gone since validation.
	remove, err := r.plan(ctx, p)
	if err != nil {
		return nil, err
	}
	if strings.Join(remove, ",") != strings.Join(planned, ",") {
		return nil, fmt.Errorf("pod %s/%s: the labels to take off changed since validation (%s, now %s)", t.Namespace, t.Name, strings.Join(planned, ","), strings.Join(remove, ","))
	}
	id, err := isolationID()
	if err != nil {
		return nil, err
	}
	removed := make(map[string]string, len(remove))
	for _, k := range remove {
		removed[k] = p.Labels[k]
	}
	record := string(mustJSON(removed))

	// One JSON patch: applied whole or not at all, and only to the pod
	// validated, still labelled for the patient, with the labels as read.
	ops := []map[string]any{
		{"op": "test", "path": "/metadata/uid", "value": string(t.UID)},
		{"op": "test", "path": "/metadata/labels/" + jsonPointer(PatientLabel), "value": t.Patient},
	}
	for _, k := range remove {
		ops = append(ops,
			map[string]any{"op": "test", "path": "/metadata/labels/" + jsonPointer(k), "value": removed[k]},
			map[string]any{"op": "remove", "path": "/metadata/labels/" + jsonPointer(k)})
	}
	ops = append(ops, map[string]any{"op": "add", "path": "/metadata/labels/" + jsonPointer(QuarantineLabel), "value": id})
	if p.Annotations == nil {
		ops = append(ops, map[string]any{"op": "add", "path": "/metadata/annotations", "value": map[string]string{QuarantinedLabelsAnnotation: record}})
	} else {
		ops = append(ops, map[string]any{"op": "add", "path": "/metadata/annotations/" + jsonPointer(QuarantinedLabelsAnnotation), "value": record})
	}
	if _, err := r.cs.CoreV1().Pods(t.Namespace).Patch(ctx, t.Name, types.JSONPatchType, mustJSON(ops), metav1.PatchOptions{}); err != nil {
		return nil, fmt.Errorf("quarantine pod %s/%s: %w", t.Namespace, t.Name, err)
	}
	return quarantineUndo{namespace: t.Namespace, pod: t.Name, removed: record}, nil
}

// Rollback: forward-only (see the type's doc).
func (r *QuarantinePod) Rollback(context.Context, Undo) error { return ErrForwardOnly }

// quarantineUndo is no undo: it says what was done, for the result's detail.
type quarantineUndo struct{ namespace, pod, removed string }

func (u quarantineUndo) Note() string {
	return cut(fmt.Sprintf("pod %s/%s quarantined, still running: labels %s taken off (kept in annotation %s); its ReplicaSet starts a replacement. Forward-only: to return it, put them back",
		u.namespace, u.pod, u.removed, QuarantinedLabelsAnnotation), quarantineNoteBytes)
}

// plan is the label keys to take off p, sorted, or why it can't be
// quarantined (the type's doc).
func (r *QuarantinePod) plan(ctx context.Context, p *corev1.Pod) ([]string, error) {
	switch {
	case p.DeletionTimestamp != nil:
		return nil, fmt.Errorf("pod %s/%s is being deleted", p.Namespace, p.Name)
	case p.Labels[QuarantineLabel] != "":
		return nil, fmt.Errorf("pod %s/%s is quarantined already", p.Namespace, p.Name)
	}
	keys := map[string]bool{}
	if owner := metav1.GetControllerOf(p); owner != nil {
		if owner.Kind != "ReplicaSet" || !strings.HasPrefix(owner.APIVersion, "apps/") {
			return nil, fmt.Errorf("pod %s/%s is controlled by %s %s: only a ReplicaSet's pod, or one with no controller, is quarantined (a StatefulSet would make a pod of the same name, a DaemonSet or Job none to replace it)", p.Namespace, p.Name, owner.Kind, owner.Name)
		}
		rs, err := r.cs.AppsV1().ReplicaSets(p.Namespace).Get(ctx, owner.Name, metav1.GetOptions{})
		if err != nil {
			return nil, err
		}
		if rs.UID != owner.UID {
			return nil, fmt.Errorf("pod %s/%s: replicaset %s is not its controller", p.Namespace, p.Name, owner.Name)
		}
		if rs.Spec.Selector == nil || len(rs.Spec.Selector.MatchExpressions) > 0 || len(rs.Spec.Selector.MatchLabels) == 0 {
			return nil, fmt.Errorf("replicaset %s/%s selects by match expressions (or nothing): removing labels may not take its pod out", p.Namespace, rs.Name)
		}
		for k := range rs.Spec.Selector.MatchLabels {
			keys[k] = true
		}
	}
	services, err := r.cs.CoreV1().Services(p.Namespace).List(ctx, metav1.ListOptions{Limit: maxServices})
	if err != nil {
		return nil, err
	}
	if services.Continue != "" || len(services.Items) > maxServices {
		return nil, fmt.Errorf("namespace %s: more than %d services, so which select pod %s can't be told", p.Namespace, maxServices, p.Name)
	}
	for _, s := range services.Items {
		if len(s.Spec.Selector) == 0 || !labels.SelectorFromSet(s.Spec.Selector).Matches(labels.Set(p.Labels)) {
			continue
		}
		for k := range s.Spec.Selector {
			keys[k] = true
		}
	}
	if len(keys) == 0 {
		return nil, fmt.Errorf("pod %s/%s: no Service or ReplicaSet selects it, so there is nothing to take it out of", p.Namespace, p.Name)
	}
	remove := make([]string, 0, len(keys))
	for k := range keys {
		if k == PatientLabel || strings.HasPrefix(k, "heals.dev/") {
			return nil, fmt.Errorf("pod %s/%s is selected by its label %s, which quarantine keeps", p.Namespace, p.Name, k)
		}
		remove = append(remove, k)
	}
	sort.Strings(remove)

	after := labels.Set{QuarantineLabel: "pending"}
	for k, v := range p.Labels {
		if !keys[k] {
			after[k] = v
		}
	}
	if err := r.staysHeld(ctx, p, labels.Set(p.Labels), after); err != nil {
		return nil, err
	}
	return remove, nil
}

// staysHeld refuses a change of a pod's labels (before to after) that
// changes which NetworkPolicies hold it in a way that may open it: a
// direction some policy governs now and none would after, or a policy that
// would select it and doesn't now. At most maxPolicies are listed; more is
// refused.
func (r *QuarantinePod) staysHeld(ctx context.Context, p *corev1.Pod, before, after labels.Set) error {
	list, err := r.cs.NetworkingV1().NetworkPolicies(p.Namespace).List(ctx, metav1.ListOptions{Limit: maxPolicies})
	if err != nil {
		return err
	}
	if list.Continue != "" || len(list.Items) > maxPolicies {
		return fmt.Errorf("namespace %s: more than %d networkpolicies, so whether quarantine keeps pod %s held can't be told", p.Namespace, maxPolicies, p.Name)
	}
	var was, will closedBy
	var left, joined []string
	for _, np := range list.Items {
		sel, err := metav1.LabelSelectorAsSelector(&np.Spec.PodSelector)
		if err != nil {
			return fmt.Errorf("networkpolicy %s/%s: %w", p.Namespace, np.Name, err)
		}
		now, then := sel.Matches(before), sel.Matches(after)
		in, out := governs(&np)
		if now {
			was.ingress, was.egress = was.ingress || in, was.egress || out
		}
		if then {
			will.ingress, will.egress = will.ingress || in, will.egress || out
		}
		switch {
		case now && !then:
			left = append(left, np.Name)
		case then && !now:
			joined = append(joined, np.Name)
		}
	}
	sort.Strings(left)
	sort.Strings(joined)
	switch {
	case len(joined) > 0:
		return fmt.Errorf("pod %s/%s: without the labels quarantine takes off, networkpolicies %s would select it, which may open it; not quarantined", p.Namespace, p.Name, strings.Join(joined, ", "))
	case (was.ingress && !will.ingress) || (was.egress && !will.egress):
		return fmt.Errorf("pod %s/%s: without the labels quarantine takes off it would leave networkpolicies %s and be open in a direction they close; isolate the pod itself first (isolate_workload or deny_egress with pod/%s)", p.Namespace, p.Name, strings.Join(left, ", "), p.Name)
	}
	return nil
}
