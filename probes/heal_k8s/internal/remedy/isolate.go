package remedy

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"net/netip"
	"sort"
	"strconv"
	"strings"
	"time"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/intstr"
	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/client-go/kubernetes"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

// Labels and annotations isolate_workload puts on what it makes.
const (
	// IsolationLabel marks a pod isolated on its own; the value is the
	// isolation's id, which the policy selects.
	IsolationLabel = "heals.dev/isolation"
	// ManagedByLabel marks the policies heal-k8s made.
	ManagedByLabel = "app.kubernetes.io/managed-by"
	managedBy      = "heal-k8s"
	// IsolatesAnnotation names the isolated workload, "deployment/<name>" or
	// "pod/<name>".
	IsolatesAnnotation = "heals.dev/isolates"
	// IsolationIDAnnotation holds the isolation's random id.
	IsolationIDAnnotation = "heals.dev/isolation-id"
	isolationPrefix       = "heals-isolate-"
	// denyEgressPrefix names deny_egress's policies, which are isolations
	// of one direction: the same labels, annotations and checks.
	denyEgressPrefix = "heals-deny-egress-"
)

// Bounds on an isolation's params and on the lookups it makes.
const (
	MaxAllowRules  = 8   // per direction
	MaxRulePorts   = 8   // per rule
	MaxPeerLabels  = 8   // per pods selector
	maxIsolations  = 100 // heal-k8s policies listed per namespace and patient
	maxPolicies    = 500 // policies listed per namespace to find others that select the target
	maxPods        = 500 // a deployment's pods listed to check their own labels
	minIPv4Prefix  = 8   // a wider CIDR is not isolation
	minIPv6Prefix  = 16
	dnsNamespace   = "kube-system"
	dnsPodLabelKey = "k8s-app"
	dnsPodLabelVal = "kube-dns"
	// cleanupTimeout bounds undoing a half-made isolation. The cleanup runs
	// even when the step's own context has ended: that is often why the
	// isolation failed halfway.
	cleanupTimeout = 10 * time.Second
)

// Isolation configures isolate_workload.
type Isolation struct {
	// Enforced says the cluster's network plugin enforces NetworkPolicy
	// (--networkpolicy-enforced). heal-k8s can't tell: a cluster without such
	// a plugin accepts a NetworkPolicy and ignores it. Without it every
	// isolation is refused, never reported as applied while doing nothing.
	Enforced bool
	// EndsEstablished says the network plugin also ends connections
	// established before a new policy (--networkpolicy-ends-established).
	// heal-k8s can't tell either; without it, an applied isolation's detail
	// says those connections may survive (IsolationNote).
	EndsEstablished bool
	// KeepEgress is egress every isolation keeps (--isolation-keep-egress),
	// such as the link from the patient's own heals probe to the healer.
	KeepEgress []networkingv1.NetworkPolicyEgressRule
	// Check, when set (--networkpolicy-check), is asked whether the plugin
	// enforces the isolation on each pod it selects: Apply waits for it, for
	// up to CheckTimeout (default DefaultEnforcementTimeout), and is reported
	// applied only then. A policy that isn't enforced in that time is
	// undone and the step fails: never "applied" while the pod's traffic
	// still flows. Without it, applied means the policy and label are made.
	Check        Enforcement
	CheckTimeout time.Duration
}

// Option configures the catalogue.
type Option func(*options)

type options struct {
	isolation    Isolation
	evidenceLogs bool
	smoke        bool
	smokeLog     *slog.Logger
}

// WithIsolation configures isolate_workload.
func WithIsolation(i Isolation) Option { return func(o *options) { o.isolation = i } }

// IsolateWorkload cuts a workload off the network with a NetworkPolicy in
// its namespace that selects only its pods and denies all ingress and egress
// except what params allow: DNS (on unless params.dns is false), the
// operator's KeepEgress, and allow_ingress / allow_egress rules. The usual
// remedy for a pod that is compromised or misbehaving towards others, while
// it stays running for inspection.
//
// Params: workload ("deployment/<name>" or "pod/<name>"), namespace
// (optional), dns (bool), allow_ingress and allow_egress (lists of rules).
// A rule is {"cidr": "10.0.0.0/24"} or {"namespace": "<ns>"} and/or
// {"pods": {label: value}} (pods alone: in the target's namespace), with
// optional "ports": [{"port": 443, "protocol": "TCP"}].
//
// A deployment's pods are selected by its selector plus the patient label; a
// pod gets the label heals.dev/isolation=<id> and the policy selects that.
// Reversible: the undo deletes exactly the policy it made, checked by UID and
// id, and takes the pod's label off again. Level 3: it cuts the workload's
// traffic, so in assist mode it waits for approval.
//
// It cuts new connections only: whether connections established before the
// policy (a reverse shell already open, say) are ended depends on the network
// plugin, and many let tracked flows go on. heal-k8s neither ends nor checks
// them, so unless the operator says the plugin ends them
// (Isolation.EndsEstablished) the applied result says so (AppliedNote);
// restart or delete the pods to end them.
//
// With egressOnly it is deny_egress: the policy governs egress alone (its
// only policy type), so the workload's ingress is left as it is, DNS is
// kept only if params.dns is true, and allow_ingress is refused. It is a
// plain NetworkPolicy, so any plugin that enforces NetworkPolicy enforces
// it, Cilium included. Everything else (the target checks, the policies
// that would keep it open, the undo) is isolate_workload's.
type IsolateWorkload struct {
	cs         kubernetes.Interface
	ps         patients.Set
	cfg        Isolation
	egressOnly bool
}

func (r *IsolateWorkload) Describe() *healsv1.RemedyDescriptor {
	if r.egressOnly {
		return descriptor("deny_egress", 3, healsv1.Reversibility_REVERSIBILITY_REVERSIBLE,
			"Deny a deployment's or pod's egress with a NetworkPolicy (DNS only if asked), keeping allowed peers; ingress is untouched. "+
				"New connections only: connections established before it may survive, depending on the network plugin.")
	}
	return descriptor("isolate_workload", 3, healsv1.Reversibility_REVERSIBILITY_REVERSIBLE,
		"Cut a deployment or pod off the network with a NetworkPolicy, keeping DNS and allowed peers. "+
			"New connections only: connections established before it may survive, depending on the network plugin.")
}

// prefix is the name prefix of the policies this remedy makes.
func (r *IsolateWorkload) prefix() string {
	if r.egressOnly {
		return denyEgressPrefix
	}
	return isolationPrefix
}

// policyTypes are the directions this remedy's policy governs.
func (r *IsolateWorkload) policyTypes() []networkingv1.PolicyType {
	if r.egressOnly {
		return []networkingv1.PolicyType{networkingv1.PolicyTypeEgress}
	}
	return []networkingv1.PolicyType{networkingv1.PolicyTypeIngress, networkingv1.PolicyTypeEgress}
}

// IsolationNote is the detail of an applied isolation.
const IsolationNote = "new connections cut; connections established before the policy may survive, depending on the network plugin: restart the pods to end them"

// IsolationEndsNote is the detail of an applied isolation when the operator
// says the network plugin ends established connections.
const IsolationEndsNote = "new and established connections cut (the operator says the network plugin ends established connections)"

func (r *IsolateWorkload) AppliedNote() string {
	if r.cfg.EndsEstablished {
		return IsolationEndsNote
	}
	return IsolationNote
}

// isolation is what Validate settles.
type isolation struct {
	patient, kind string
	uid           types.UID
	ingress       []networkingv1.NetworkPolicyIngressRule
	egress        []networkingv1.NetworkPolicyEgressRule
}

func (r *IsolateWorkload) Validate(ctx context.Context, patient string, params map[string]any) (Target, error) {
	if !r.cfg.Enforced {
		return Target{}, errors.New("isolation needs a network plugin that enforces NetworkPolicy; start heal-k8s with --networkpolicy-enforced once the cluster has one")
	}
	workload, _ := params["workload"].(string)
	kind, name, ok := strings.Cut(workload, "/")
	if !ok || (kind != "deployment" && kind != "pod") || name == "" {
		return Target{}, fmt.Errorf("workload must be deployment/<name> or pod/<name>, got %q", workload)
	}
	plan := isolation{patient: patient, kind: kind}
	var err error
	if plan.ingress, plan.egress, err = r.rules(params); err != nil {
		return Target{}, err
	}
	var ns string
	var pods []labels.Set // the labels of the pods the policy will select
	switch kind {
	case "deployment":
		d, err := deployment(ctx, r.cs, r.ps, patient, params)
		if err != nil {
			return Target{}, err
		}
		sel, err := deploymentPods(d, patient)
		if err != nil {
			return Target{}, err
		}
		if pods, err = r.podLabels(ctx, d, sel); err != nil {
			return Target{}, err
		}
		ns, plan.uid = d.Namespace, d.UID
	case "pod":
		p, err := patientPod(ctx, r.cs, r.ps, patient, params, name)
		if err != nil {
			return Target{}, err
		}
		ns, plan.uid, pods = p.Namespace, p.UID, []labels.Set{isolatedPod(p.Labels, "pending")}
	}
	if existing, err := isolatedBy(ctx, r.cs, ns, patient, workload); err != nil {
		return Target{}, err
	} else if existing != "" {
		// Either kind: an isolation already denies egress, and a second
		// heals policy's allow rules would open what the first one closes.
		return Target{}, fmt.Errorf("%s is already isolated by networkpolicy %s/%s", workload, ns, existing)
	}
	if _, err := r.nothingElseOpens(ctx, ns, workload, pods); err != nil {
		return Target{}, err
	}
	return Target{Namespace: ns, Name: name, Params: map[string]any{"isolation": plan}}, nil
}

func (r *IsolateWorkload) Apply(ctx context.Context, t Target) (Undo, error) {
	plan, ok := t.Params["isolation"].(isolation)
	if !ok {
		return nil, errors.New("not an isolate_workload target")
	}
	id, err := isolationID()
	if err != nil {
		return nil, err
	}
	// The target is read again: it must still be the one validated.
	var selector *metav1.LabelSelector
	var owner metav1.OwnerReference
	var pods []labels.Set
	switch plan.kind {
	case "deployment":
		d, err := r.cs.AppsV1().Deployments(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
		if err != nil {
			return nil, err
		}
		if d.UID != plan.uid || d.Labels[PatientLabel] != plan.patient {
			return nil, fmt.Errorf("deployment %s/%s changed since validation", t.Namespace, t.Name)
		}
		if selector, err = deploymentPods(d, plan.patient); err != nil {
			return nil, err
		}
		if pods, err = r.podLabels(ctx, d, selector); err != nil {
			return nil, err
		}
		owner = metav1.OwnerReference{APIVersion: "apps/v1", Kind: "Deployment", Name: d.Name, UID: d.UID}
	case "pod":
		p, err := r.cs.CoreV1().Pods(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
		if err != nil {
			return nil, err
		}
		if p.UID != plan.uid || p.Labels[PatientLabel] != plan.patient {
			return nil, fmt.Errorf("pod %s/%s changed since validation", t.Namespace, t.Name)
		}
		pods = []labels.Set{isolatedPod(p.Labels, id)}
		selector = &metav1.LabelSelector{MatchLabels: map[string]string{PatientLabel: plan.patient, IsolationLabel: id}}
		owner = metav1.OwnerReference{APIVersion: "v1", Kind: "Pod", Name: t.Name, UID: plan.uid}
	}
	// Checked again just before the policy is made. A direction that
	// another policy already closes stays closed: this policy's allow rules
	// for it (DNS, the kept egress, params) would add to that policy and open
	// it, so they are left out.
	closed, err := r.nothingElseOpens(ctx, t.Namespace, plan.kind+"/"+t.Name, pods)
	if err != nil {
		return nil, err
	}
	if closed.ingress {
		plan.ingress = []networkingv1.NetworkPolicyIngressRule{}
	}
	if closed.egress {
		plan.egress = []networkingv1.NetworkPolicyEgressRule{}
	}

	policy := &networkingv1.NetworkPolicy{
		ObjectMeta: metav1.ObjectMeta{
			Name: r.prefix() + id, Namespace: t.Namespace,
			Labels:      map[string]string{PatientLabel: plan.patient, ManagedByLabel: managedBy},
			Annotations: map[string]string{IsolatesAnnotation: plan.kind + "/" + t.Name, IsolationIDAnnotation: id},
			// Deleted with its workload by the garbage collector.
			OwnerReferences: []metav1.OwnerReference{owner},
		},
		Spec: networkingv1.NetworkPolicySpec{
			PodSelector: *selector,
			PolicyTypes: r.policyTypes(),
			Ingress:     plan.ingress,
			Egress:      plan.egress,
		},
	}
	created, err := r.cs.NetworkingV1().NetworkPolicies(t.Namespace).Create(ctx, policy, metav1.CreateOptions{})
	if err != nil {
		// The API server may have made it and the answer been lost (the
		// context ended, say): delete it by its name and id, never leave a
		// half-made isolation that blocks the next one.
		if cerr := r.cleanup(ctx, isolationUndo{namespace: t.Namespace, policy: policy.Name, id: id}); cerr != nil {
			return nil, fmt.Errorf("%w; and networkpolicy %s/%s may remain: %v", err, t.Namespace, policy.Name, cerr)
		}
		return nil, err
	}
	undo := isolationUndo{namespace: t.Namespace, policy: created.Name, policyUID: created.UID, id: id}
	want := selector.MatchLabels
	if plan.kind == "pod" {
		// Only the pod validated, and only while it still carries the
		// patient label, gets the isolation label.
		patch := mustJSON([]map[string]any{
			{"op": "test", "path": "/metadata/uid", "value": string(plan.uid)},
			{"op": "test", "path": "/metadata/labels/" + jsonPointer(PatientLabel), "value": plan.patient},
			{"op": "add", "path": "/metadata/labels/" + jsonPointer(IsolationLabel), "value": id},
		})
		if _, err := r.cs.CoreV1().Pods(t.Namespace).Patch(ctx, t.Name, types.JSONPatchType, patch, metav1.PatchOptions{}); err != nil {
			// Nothing is left behind: the policy selects no pod yet.
			if cerr := r.cleanup(ctx, undo); cerr != nil {
				return nil, fmt.Errorf("label pod %s/%s: %w; and networkpolicy %s/%s could not be deleted: %v", t.Namespace, t.Name, err, t.Namespace, undo.policy, cerr)
			}
			return nil, fmt.Errorf("label pod %s/%s: %w", t.Namespace, t.Name, err)
		}
		undo.pod, undo.podUID = t.Name, plan.uid
	}
	if err := r.enforced(ctx, plan.kind, t, plan.uid, selector, want); err != nil {
		cctx, cancel := cleanupContext(ctx)
		defer cancel()
		if rerr := r.Rollback(cctx, undo); rerr != nil {
			return nil, fmt.Errorf("%w; and undoing the isolation failed: %v", err, rerr)
		}
		return nil, fmt.Errorf("%w; undone", err)
	}
	return undo, nil
}

// enforced waits until the network plugin enforces the isolation on every
// pod it selects (Isolation.Check), or not at all without a check. A pod
// isolated on its own is enforced once the plugin has taken in its new
// label; a deployment's pods are selected by labels they already carry.
func (r *IsolateWorkload) enforced(ctx context.Context, kind string, t Target, uid types.UID, sel *metav1.LabelSelector, want map[string]string) error {
	if r.cfg.Check == nil {
		return nil
	}
	if kind == "pod" {
		return waitEnforced(ctx, r.cfg.Check, r.checkTimeout(), t.Namespace, t.Name, uid, want)
	}
	s, err := metav1.LabelSelectorAsSelector(sel)
	if err != nil {
		return err
	}
	list, err := r.cs.CoreV1().Pods(t.Namespace).List(ctx, metav1.ListOptions{LabelSelector: s.String(), Limit: maxPods})
	if err != nil {
		return err
	}
	deadline := time.Now().Add(r.checkTimeout())
	for _, p := range list.Items {
		if p.Status.Phase == corev1.PodSucceeded || p.Status.Phase == corev1.PodFailed || p.DeletionTimestamp != nil {
			continue
		}
		if err := waitEnforced(ctx, r.cfg.Check, time.Until(deadline), t.Namespace, p.Name, p.UID, want); err != nil {
			return err
		}
	}
	return nil
}

func (r *IsolateWorkload) checkTimeout() time.Duration {
	if r.cfg.CheckTimeout > 0 {
		return r.cfg.CheckTimeout
	}
	return DefaultEnforcementTimeout
}

// RunTimeout is the step deadline an isolation needs: with a check, room
// for the wait, its undo, and the calls around them.
func (r *IsolateWorkload) RunTimeout() time.Duration {
	if r.cfg.Check == nil {
		return 0
	}
	return r.checkTimeout() + cleanupTimeout + 20*time.Second
}

func (r *IsolateWorkload) Rollback(ctx context.Context, u Undo) error {
	undo, ok := u.(isolationUndo)
	if !ok {
		return errors.New("not an isolate_workload undo")
	}
	err := r.deletePolicy(ctx, undo)
	if undo.pod != "" && (err == nil || apierrors.IsNotFound(err)) {
		// Off again only if it is still this isolation's label on this pod.
		patch := mustJSON([]map[string]any{
			{"op": "test", "path": "/metadata/uid", "value": string(undo.podUID)},
			{"op": "test", "path": "/metadata/labels/" + jsonPointer(IsolationLabel), "value": undo.id},
			{"op": "remove", "path": "/metadata/labels/" + jsonPointer(IsolationLabel)},
		})
		_, perr := r.cs.CoreV1().Pods(undo.namespace).Patch(ctx, undo.pod, types.JSONPatchType, patch, metav1.PatchOptions{})
		// A pod that is gone, or relabelled since, keeps what it has: no
		// policy selects this id any more.
		if perr != nil && !apierrors.IsNotFound(perr) && !apierrors.IsInvalid(perr) && !apierrors.IsConflict(perr) && err == nil {
			err = fmt.Errorf("unlabel pod %s/%s: %w", undo.namespace, undo.pod, perr)
		}
	}
	if apierrors.IsNotFound(err) {
		return fmt.Errorf("networkpolicy %s/%s is already gone", undo.namespace, undo.policy)
	}
	return err
}

// isolationUndo is all a rollback needs: a few names and ids, no copy of the
// workload.
type isolationUndo struct {
	namespace, policy string
	policyUID         types.UID
	id                string
	pod               string // set when a pod was labelled
	podUID            types.UID
}

// deletePolicy deletes the policy an isolation made, and nothing else: the
// one by that name, with that UID and id, unchanged between the read and
// the delete.
func (r *IsolateWorkload) deletePolicy(ctx context.Context, undo isolationUndo) error {
	api := r.cs.NetworkingV1().NetworkPolicies(undo.namespace)
	p, err := api.Get(ctx, undo.policy, metav1.GetOptions{})
	if err != nil {
		return err
	}
	// No UID only after a Create whose answer was lost: the random id alone
	// then names the policy.
	if (undo.policyUID != "" && p.UID != undo.policyUID) || undo.id == "" || p.Annotations[IsolationIDAnnotation] != undo.id || p.Labels[ManagedByLabel] != managedBy {
		return fmt.Errorf("networkpolicy %s/%s is not the one this isolation made", undo.namespace, undo.policy)
	}
	uid, rv := p.UID, p.ResourceVersion
	return api.Delete(ctx, undo.policy, metav1.DeleteOptions{Preconditions: &metav1.Preconditions{UID: &uid, ResourceVersion: &rv}})
}

// cleanup deletes the policy of a half-made isolation, with a context of its
// own: the step's may have ended, which is often why it failed. A policy
// that is not there is no error.
func (r *IsolateWorkload) cleanup(ctx context.Context, undo isolationUndo) error {
	ctx, cancel := cleanupContext(ctx)
	defer cancel()
	if err := r.deletePolicy(ctx, undo); err != nil && !apierrors.IsNotFound(err) {
		return err
	}
	return nil
}

// cleanupContext keeps ctx's values but not its cancellation or deadline,
// and has a bound of its own.
func cleanupContext(ctx context.Context) (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.WithoutCancel(ctx), cleanupTimeout)
}

// isolatedPod is a pod's labels as the isolation's policy will see them.
func isolatedPod(podLabels map[string]string, id string) labels.Set {
	out := labels.Set{IsolationLabel: id}
	for k, v := range podLabels {
		if k != IsolationLabel {
			out[k] = v
		}
	}
	return out
}

// closedBy says which directions a policy selecting the target already
// closes without allowing anything.
type closedBy struct{ ingress, egress bool }

// nothingElseOpens refuses an isolation that would not cut the workload
// off. NetworkPolicies add up: traffic that any policy selecting a pod
// allows stays allowed, whatever another one denies. So a policy in the
// namespace that selects pods with any of these label sets and has an allow
// rule (ingress or egress) is named and the isolation refused, not reported
// as applied. It also reports the directions that a policy selecting them
// closes with no allow rule: an isolation must add no allow rule there, or
// it would open what was closed. At most maxPolicies are listed; more is
// refused. Policies outside the NetworkPolicy API (a plugin's own,
// cluster-wide ones) are not seen.
func (r *IsolateWorkload) nothingElseOpens(ctx context.Context, ns, workload string, pods []labels.Set) (closedBy, error) {
	var closed closedBy
	list, err := r.cs.NetworkingV1().NetworkPolicies(ns).List(ctx, metav1.ListOptions{Limit: maxPolicies})
	if err != nil {
		return closed, err
	}
	if list.Continue != "" || len(list.Items) > maxPolicies {
		return closed, fmt.Errorf("namespace %s: more than %d networkpolicies, so whether others keep %s open can't be told", ns, maxPolicies, workload)
	}
	var open []string
	for _, p := range list.Items {
		sel, err := metav1.LabelSelectorAsSelector(&p.Spec.PodSelector)
		selects := err != nil
		for _, set := range pods {
			selects = selects || sel.Matches(set)
		}
		if !selects {
			continue
		}
		in, out := governs(&p)
		// deny_egress leaves ingress as it is: only another policy's egress
		// allow rules keep the workload open.
		if r.egressOnly && !(out && len(p.Spec.Egress) > 0) {
			closed.egress = closed.egress || out
			continue
		}
		if allows(&p) {
			open = append(open, p.Name)
			continue
		}
		closed.ingress = closed.ingress || in
		closed.egress = closed.egress || out
	}
	if len(open) > 0 {
		sort.Strings(open)
		return closed, fmt.Errorf("networkpolicies %s in %s also select %s and allow traffic; policies add up, so it would not be cut off: remove or narrow them first", strings.Join(open, ", "), ns, workload)
	}
	return closed, nil
}

// podLabels are the label sets a deployment's isolation must be checked
// against: its pod template's, and those of its running pods, which can
// carry more (an earlier pod isolation's heals.dev/isolation,
// pod-template-hash, labels an admission webhook adds). At most maxPods are
// listed; more is refused.
//
// The pods are listed with the deployment's own selector, not the narrowed
// one (sel), so pods the policy would not select are seen too: a pod of an
// older revision, left by an unfinished rollout, may predate the patient
// label or use the host network. Either kind keeps its network while the
// deployment would be reported isolated, so a pod that hasn't finished and
// is either is refused.
func (r *IsolateWorkload) podLabels(ctx context.Context, d *appsv1.Deployment, sel *metav1.LabelSelector) ([]labels.Set, error) {
	own, err := metav1.LabelSelectorAsSelector(d.Spec.Selector)
	if err != nil {
		return nil, fmt.Errorf("deployment %s/%s: %w", d.Namespace, d.Name, err)
	}
	narrowed, err := metav1.LabelSelectorAsSelector(sel)
	if err != nil {
		return nil, fmt.Errorf("deployment %s/%s: %w", d.Namespace, d.Name, err)
	}
	list, err := r.cs.CoreV1().Pods(d.Namespace).List(ctx, metav1.ListOptions{LabelSelector: own.String(), Limit: maxPods})
	if err != nil {
		return nil, err
	}
	if list.Continue != "" || len(list.Items) > maxPods {
		return nil, fmt.Errorf("deployment %s/%s: more than %d pods, so whether other policies keep them open can't be told", d.Namespace, d.Name, maxPods)
	}
	out := []labels.Set{labels.Set(d.Spec.Template.Labels)}
	for _, p := range list.Items {
		finished := p.Status.Phase == corev1.PodSucceeded || p.Status.Phase == corev1.PodFailed
		switch {
		case !finished && p.Spec.HostNetwork:
			return nil, fmt.Errorf("deployment %s/%s: pod %s uses the host network, which a NetworkPolicy doesn't isolate", d.Namespace, d.Name, p.Name)
		case !finished && !narrowed.Matches(labels.Set(p.Labels)):
			return nil, fmt.Errorf("deployment %s/%s: pod %s isn't labelled %s=%s, so the policy would not select it", d.Namespace, d.Name, p.Name, PatientLabel, d.Spec.Template.Labels[PatientLabel])
		case narrowed.Matches(labels.Set(p.Labels)):
			out = append(out, labels.Set(p.Labels))
		}
	}
	return out, nil
}

// governs says which directions a policy governs: ingress when its policy
// types name it or are empty, egress when they name it or are empty and it
// has egress rules (the API's defaulting).
func governs(p *networkingv1.NetworkPolicy) (ingress, egress bool) {
	ingress, egress = len(p.Spec.PolicyTypes) == 0, len(p.Spec.PolicyTypes) == 0 && len(p.Spec.Egress) > 0
	for _, t := range p.Spec.PolicyTypes {
		switch t {
		case networkingv1.PolicyTypeIngress:
			ingress = true
		case networkingv1.PolicyTypeEgress:
			egress = true
		}
	}
	return ingress, egress
}

// allows says whether a policy has a rule that lets traffic in or out of
// the pods it selects. One with only policy types and no rules only denies.
func allows(p *networkingv1.NetworkPolicy) bool {
	ingress, egress := governs(p)
	return (ingress && len(p.Spec.Ingress) > 0) || (egress && len(p.Spec.Egress) > 0)
}

// isolatedBy names the heal-k8s policy that already isolates workload in ns
// for patient, if any; patient "" means for any patient. At most
// maxIsolations are listed; more is refused.
func isolatedBy(ctx context.Context, cs kubernetes.Interface, ns, patient, workload string) (string, error) {
	selector := ManagedByLabel + "=" + managedBy
	if patient != "" {
		selector += "," + PatientLabel + "=" + patient
	}
	list, err := cs.NetworkingV1().NetworkPolicies(ns).List(ctx, metav1.ListOptions{LabelSelector: selector, Limit: maxIsolations})
	if err != nil {
		return "", err
	}
	if list.Continue != "" || len(list.Items) > maxIsolations {
		return "", fmt.Errorf("namespace %s: more than %d heal-k8s networkpolicies (%s)", ns, maxIsolations, selector)
	}
	for _, p := range list.Items {
		if p.Annotations[IsolatesAnnotation] == workload {
			return p.Name, nil
		}
	}
	return "", nil
}

// deploymentPods is the selector of a deployment's pods, narrowed to the
// patient's: its own selector plus the patient label, which its template
// must carry. A NetworkPolicy doesn't apply to host-network pods, so those
// are refused rather than reported as isolated.
func deploymentPods(d *appsv1.Deployment, patient string) (*metav1.LabelSelector, error) {
	if d.Spec.Selector == nil || (len(d.Spec.Selector.MatchLabels) == 0 && len(d.Spec.Selector.MatchExpressions) == 0) {
		return nil, fmt.Errorf("deployment %s/%s has no usable selector", d.Namespace, d.Name)
	}
	if d.Spec.Template.Labels[PatientLabel] != patient {
		return nil, fmt.Errorf("deployment %s/%s: its pods aren't labelled %s=%s, so a policy would select none", d.Namespace, d.Name, PatientLabel, patient)
	}
	if d.Spec.Template.Spec.HostNetwork {
		return nil, fmt.Errorf("deployment %s/%s uses the host network, which a NetworkPolicy doesn't isolate", d.Namespace, d.Name)
	}
	if v, ok := d.Spec.Selector.MatchLabels[PatientLabel]; ok && v != patient {
		return nil, fmt.Errorf("deployment %s/%s selects another patient's pods", d.Namespace, d.Name)
	}
	sel := d.Spec.Selector.DeepCopy()
	if sel.MatchLabels == nil {
		sel.MatchLabels = map[string]string{}
	}
	sel.MatchLabels[PatientLabel] = patient
	return sel, nil
}

// patientPod gets the pod named name in the patient's namespace, labelled for
// the patient. One Get, no list.
func patientPod(ctx context.Context, cs kubernetes.Interface, ps patients.Set, patient string, params map[string]any, name string) (*corev1.Pod, error) {
	ns, err := namespace(ps, patient, params)
	if err != nil {
		return nil, err
	}
	p, err := cs.CoreV1().Pods(ns).Get(ctx, name, metav1.GetOptions{})
	if err != nil || p.Labels[PatientLabel] != patient || p.Namespace != ns {
		return nil, fmt.Errorf("no pod %s/%s labelled %s=%s", ns, name, PatientLabel, patient)
	}
	if p.Spec.HostNetwork {
		return nil, fmt.Errorf("pod %s/%s uses the host network, which a NetworkPolicy doesn't isolate", ns, name)
	}
	if p.DeletionTimestamp != nil {
		return nil, fmt.Errorf("pod %s/%s is being deleted", ns, name)
	}
	return p, nil
}

// rules builds the policy's ingress and egress from params and the
// operator's config. Nothing in params is taken without being checked.
func (r *IsolateWorkload) rules(params map[string]any) ([]networkingv1.NetworkPolicyIngressRule, []networkingv1.NetworkPolicyEgressRule, error) {
	// deny_egress keeps DNS only when asked: resolving names is itself a
	// way out (DNS tunnelling) for a workload whose egress is denied.
	dns := !r.egressOnly
	if v, ok := params["allow_ingress"]; ok && v != nil && r.egressOnly {
		return nil, nil, errors.New("deny_egress leaves ingress as it is: params.allow_ingress is not taken")
	}
	if v, ok := params["dns"]; ok && v != nil {
		b, isBool := v.(bool)
		if !isBool {
			return nil, nil, errors.New("params.dns must be true or false")
		}
		dns = b
	}
	in, err := allowList(params, "allow_ingress")
	if err != nil {
		return nil, nil, err
	}
	out, err := allowList(params, "allow_egress")
	if err != nil {
		return nil, nil, err
	}
	ingress := []networkingv1.NetworkPolicyIngressRule{}
	for _, rule := range in {
		ingress = append(ingress, networkingv1.NetworkPolicyIngressRule{From: rule.peers, Ports: rule.ports})
	}
	egress := []networkingv1.NetworkPolicyEgressRule{}
	if dns {
		egress = append(egress, DNSEgress())
	}
	for _, k := range r.cfg.KeepEgress {
		egress = append(egress, *k.DeepCopy())
	}
	for _, rule := range out {
		egress = append(egress, networkingv1.NetworkPolicyEgressRule{To: rule.peers, Ports: rule.ports})
	}
	return ingress, egress, nil
}

// DNSEgress allows DNS to the cluster's resolver: kube-dns pods in
// kube-system (CoreDNS keeps that label), UDP and TCP port 53.
func DNSEgress() networkingv1.NetworkPolicyEgressRule {
	udp, tcp := corev1.ProtocolUDP, corev1.ProtocolTCP
	port := intstr.FromInt32(53)
	return networkingv1.NetworkPolicyEgressRule{
		To: []networkingv1.NetworkPolicyPeer{{
			NamespaceSelector: &metav1.LabelSelector{MatchLabels: map[string]string{corev1.LabelMetadataName: dnsNamespace}},
			PodSelector:       &metav1.LabelSelector{MatchLabels: map[string]string{dnsPodLabelKey: dnsPodLabelVal}},
		}},
		Ports: []networkingv1.NetworkPolicyPort{{Protocol: &udp, Port: &port}, {Protocol: &tcp, Port: &port}},
	}
}

type allowRule struct {
	peers []networkingv1.NetworkPolicyPeer
	ports []networkingv1.NetworkPolicyPort
}

// allowList reads params[key]: at most MaxAllowRules rules.
func allowList(params map[string]any, key string) ([]allowRule, error) {
	v, ok := params[key]
	if !ok || v == nil {
		return nil, nil
	}
	list, isList := v.([]any)
	if !isList {
		return nil, fmt.Errorf("params.%s must be a list of rules", key)
	}
	if len(list) > MaxAllowRules {
		return nil, fmt.Errorf("params.%s: at most %d rules", key, MaxAllowRules)
	}
	out := make([]allowRule, 0, len(list))
	for i, item := range list {
		m, isMap := item.(map[string]any)
		if !isMap {
			return nil, fmt.Errorf("params.%s[%d] must be an object", key, i)
		}
		rule, err := parseRule(m)
		if err != nil {
			return nil, fmt.Errorf("params.%s[%d]: %w", key, i, err)
		}
		out = append(out, rule)
	}
	return out, nil
}

// parseRule reads one rule: a peer (cidr, or namespace and/or pods) and
// optional ports. A rule without a peer would open a port to everyone, and is
// refused; so are unknown fields.
func parseRule(m map[string]any) (allowRule, error) {
	for k := range m {
		switch k {
		case "cidr", "namespace", "pods", "ports":
		default:
			return allowRule{}, fmt.Errorf("unknown field %q", k)
		}
	}
	var rule allowRule
	var peer networkingv1.NetworkPolicyPeer
	if v, ok := m["cidr"]; ok {
		if _, has := m["namespace"]; has {
			return allowRule{}, errors.New("give cidr or namespace/pods, not both")
		}
		if _, has := m["pods"]; has {
			return allowRule{}, errors.New("give cidr or namespace/pods, not both")
		}
		s, _ := v.(string)
		prefix, err := netip.ParsePrefix(s)
		if err != nil || prefix != prefix.Masked() {
			return allowRule{}, fmt.Errorf("cidr %q is not a network in CIDR form", s)
		}
		// An IPv4-mapped IPv6 network (::ffff:0:0/96 and inside it) is an
		// IPv4 network in disguise: Go's net.IPNet, which some network
		// plugins use, reads ::ffff:0:0/96 as 0.0.0.0/0. Write it as IPv4.
		if prefix.Addr().Is4In6() {
			return allowRule{}, fmt.Errorf("cidr %q is IPv4-mapped; give the IPv4 network", s)
		}
		minBits := minIPv4Prefix
		if prefix.Addr().Is6() {
			minBits = minIPv6Prefix
		}
		if prefix.Bits() < minBits {
			return allowRule{}, fmt.Errorf("cidr %q is too wide to isolate anything", s)
		}
		peer.IPBlock = &networkingv1.IPBlock{CIDR: prefix.String()}
	}
	if v, ok := m["namespace"]; ok {
		s, _ := v.(string)
		if errs := validation.IsDNS1123Label(s); len(errs) > 0 {
			return allowRule{}, fmt.Errorf("namespace %q: %s", s, strings.Join(errs, "; "))
		}
		peer.NamespaceSelector = &metav1.LabelSelector{MatchLabels: map[string]string{corev1.LabelMetadataName: s}}
	}
	if v, ok := m["pods"]; ok {
		labels, err := peerLabels(v)
		if err != nil {
			return allowRule{}, err
		}
		peer.PodSelector = &metav1.LabelSelector{MatchLabels: labels}
	}
	if peer.IPBlock == nil && peer.NamespaceSelector == nil && peer.PodSelector == nil {
		return allowRule{}, errors.New("needs a peer: cidr, namespace or pods")
	}
	rule.peers = []networkingv1.NetworkPolicyPeer{peer}
	if v, ok := m["ports"]; ok {
		ports, err := parsePorts(v)
		if err != nil {
			return allowRule{}, err
		}
		rule.ports = ports
	}
	return rule, nil
}

// peerLabels reads a pods selector: 1 to MaxPeerLabels valid labels. An
// empty one would select every pod.
func peerLabels(v any) (map[string]string, error) {
	m, ok := v.(map[string]any)
	if !ok || len(m) == 0 || len(m) > MaxPeerLabels {
		return nil, fmt.Errorf("pods must be an object of 1 to %d labels", MaxPeerLabels)
	}
	out := make(map[string]string, len(m))
	for k, raw := range m {
		val, isString := raw.(string)
		if !isString {
			return nil, fmt.Errorf("pods label %q: value must be a string", k)
		}
		if errs := validation.IsQualifiedName(k); len(errs) > 0 {
			return nil, fmt.Errorf("pods label key %q: %s", k, strings.Join(errs, "; "))
		}
		if errs := validation.IsValidLabelValue(val); len(errs) > 0 {
			return nil, fmt.Errorf("pods label %q value %q: %s", k, val, strings.Join(errs, "; "))
		}
		out[k] = val
	}
	return out, nil
}

// parsePorts reads 1 to MaxRulePorts ports: {"port": 1-65535, "protocol":
// TCP (default), UDP or SCTP}.
func parsePorts(v any) ([]networkingv1.NetworkPolicyPort, error) {
	list, ok := v.([]any)
	if !ok || len(list) == 0 || len(list) > MaxRulePorts {
		return nil, fmt.Errorf("ports must be a list of 1 to %d ports", MaxRulePorts)
	}
	out := make([]networkingv1.NetworkPolicyPort, 0, len(list))
	for i, item := range list {
		m, isMap := item.(map[string]any)
		if !isMap {
			return nil, fmt.Errorf("ports[%d] must be an object", i)
		}
		for k := range m {
			if k != "port" && k != "protocol" {
				return nil, fmt.Errorf("ports[%d]: unknown field %q", i, k)
			}
		}
		// JSON numbers arrive as floats.
		n, isNum := m["port"].(float64)
		if !isNum || n != float64(int32(n)) || n < 1 || n > 65535 {
			return nil, fmt.Errorf("ports[%d]: port must be a whole number from 1 to 65535", i)
		}
		proto := corev1.ProtocolTCP
		if p, has := m["protocol"]; has {
			s, _ := p.(string)
			switch corev1.Protocol(s) {
			case corev1.ProtocolTCP, corev1.ProtocolUDP, corev1.ProtocolSCTP:
				proto = corev1.Protocol(s)
			default:
				return nil, fmt.Errorf("ports[%d]: protocol must be TCP, UDP or SCTP", i)
			}
		}
		port := intstr.FromInt32(int32(n))
		out = append(out, networkingv1.NetworkPolicyPort{Protocol: &proto, Port: &port})
	}
	return out, nil
}

// ParseKeepEgress reads --isolation-keep-egress: comma-separated
// "cidr:port[/protocol]", for example "10.96.0.20/32:7443". Each becomes an
// egress rule every isolation keeps.
func ParseKeepEgress(spec string) ([]networkingv1.NetworkPolicyEgressRule, error) {
	var out []networkingv1.NetworkPolicyEgressRule
	for _, entry := range strings.Split(spec, ",") {
		entry = strings.TrimSpace(entry)
		if entry == "" {
			continue
		}
		i := strings.LastIndex(entry, ":")
		if i < 0 {
			return nil, fmt.Errorf("isolation keep egress %q is not cidr:port[/protocol]", entry)
		}
		cidr, portSpec := entry[:i], entry[i+1:]
		portStr, protocol, _ := strings.Cut(portSpec, "/")
		port, err := strconv.Atoi(portStr)
		if err != nil {
			return nil, fmt.Errorf("isolation keep egress %q: bad port", entry)
		}
		pm := map[string]any{"port": float64(port)}
		if protocol != "" {
			pm["protocol"] = strings.ToUpper(protocol)
		}
		rule, err := parseRule(map[string]any{"cidr": cidr, "ports": []any{pm}})
		if err != nil {
			return nil, fmt.Errorf("isolation keep egress %q: %w", entry, err)
		}
		out = append(out, networkingv1.NetworkPolicyEgressRule{To: rule.peers, Ports: rule.ports})
	}
	if len(out) > MaxAllowRules {
		return nil, fmt.Errorf("isolation keep egress: at most %d entries", MaxAllowRules)
	}
	return out, nil
}

func isolationID() (string, error) {
	b := make([]byte, 8)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

// jsonPointer escapes a label key for a JSON Patch path (RFC 6901).
func jsonPointer(s string) string {
	return strings.NewReplacer("~", "~0", "/", "~1").Replace(s)
}
