package remedy

import (
	"context"
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/protobuf/types/known/structpb"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/client-go/kubernetes"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

// The bounds of what capture_evidence captures. Every string is valid UTF-8
// and cut on a character boundary; the whole evidence, encoded as JSON, is
// at most EvidenceBytes: pods past it are left out and counted.
const (
	EvidencePods           = 3    // a deployment's pods captured, by name
	EvidenceContainers     = 4    // containers per pod whose logs are read
	EvidenceLogLines       = 50   // the last lines of each container's log
	EvidenceLogBytes       = 4096 // of each container's log
	EvidenceSpecBytes      = 8192 // a pod's spec, as JSON
	EvidenceLabelsBytes    = 2048 // a pod's labels, as JSON
	EvidenceStatuses       = 16   // container statuses (images, digests) per pod
	EvidencePolicies       = 8    // policies selecting a pod, by name
	EvidencePolicyBytes    = 1024 // each one's spec, as JSON
	EvidenceFieldBytes     = 512  // any other string
	EvidenceBytes          = 96 * 1024
	evidenceErrorBytes     = 200
	evidenceListedPolicies = maxPolicies
)

// evidenceBytes is EvidenceBytes; a test lowers it.
var evidenceBytes = EvidenceBytes

// CaptureEvidence records, before a security treatment changes anything,
// what a person investigating will want and may not find afterwards: for a
// pod (or each of a deployment's first EvidencePods pods) its spec, labels,
// node and phase, every container's image and image digest (ephemeral
// containers included: a `kubectl debug` shell is one), and the
// NetworkPolicies in the namespace that select it. Read-only: level 0, and
// its undo does nothing.
//
// Container logs can hold secrets, and evidence is kept for good, so they
// are captured only when the operator turns them on (WithEvidenceLogs,
// --evidence-logs): then the last EvidenceLogLines lines of up to
// EvidenceContainers containers' logs, with obvious secrets redacted
// (redact: best-effort). The evidence says which (logs_captured).
//
// What it captures goes to the healer in the result's evidence, never into
// heal-k8s's own log or undo data. A part it can't read (a container's log,
// say) is recorded with its error; the step fails only when the target
// itself can't be read, or isn't the one validated.
//
// Params: workload ("pod/<name>" or "deployment/<name>"), namespace
// (optional), as isolate_workload takes them.
type CaptureEvidence struct {
	cs   kubernetes.Interface
	ps   patients.Set
	logs bool // capture container logs (redacted)
}

// WithEvidenceLogs makes capture_evidence capture the last lines of
// container logs, redacted. Off by default: logs can hold secrets.
func WithEvidenceLogs(on bool) Option { return func(o *options) { o.evidenceLogs = on } }

func (r *CaptureEvidence) Describe() *healsv1.RemedyDescriptor {
	what := "spec, image digests"
	if r.logs {
		what += ", last log lines (redacted)"
	}
	return descriptor("capture_evidence", 0, healsv1.Reversibility_REVERSIBILITY_REVERSIBLE,
		"Read-only: capture a pod's (or a deployment's pods') "+what+" and the NetworkPolicies that select it into the treatment's record.")
}

func (r *CaptureEvidence) Validate(ctx context.Context, patient string, params map[string]any) (Target, error) {
	workload, _ := params["workload"].(string)
	kind, name, ok := strings.Cut(workload, "/")
	if !ok || (kind != "deployment" && kind != "pod") || name == "" {
		return Target{}, fmt.Errorf("workload must be deployment/<name> or pod/<name>, got %q", workload)
	}
	if kind == "deployment" {
		d, err := deployment(ctx, r.cs, r.ps, patient, params)
		if err != nil {
			return Target{}, err
		}
		return targetOf(d, patient, map[string]any{"kind": kind}), nil
	}
	ns, err := namespace(r.ps, patient, params)
	if err != nil {
		return Target{}, err
	}
	p, err := r.cs.CoreV1().Pods(ns).Get(ctx, name, metav1.GetOptions{})
	if err != nil || p.Labels[PatientLabel] != patient || p.Namespace != ns {
		return Target{}, fmt.Errorf("no pod %s/%s labelled %s=%s", ns, name, PatientLabel, patient)
	}
	return targetOf(p, patient, map[string]any{"kind": kind}), nil
}

func (r *CaptureEvidence) Apply(ctx context.Context, t Target) (Undo, error) {
	kind, _ := t.Params["kind"].(string)
	pods, omitted, err := r.pods(ctx, kind, t)
	if err != nil {
		return nil, err
	}
	policies, policiesErr := r.policies(ctx, t.Namespace)

	ev := map[string]any{
		"captured_at":   time.Now().UTC().Format(time.RFC3339),
		"workload":      kind + "/" + t.Name,
		"namespace":     t.Namespace,
		"logs_captured": r.logs,
	}
	if policiesErr != nil {
		ev["network_policies_error"] = cut(policiesErr.Error(), evidenceErrorBytes)
	}
	captured := []any{}
	for i, p := range pods {
		one := r.pod(ctx, p, policies)
		captured = append(captured, one)
		ev["pods"] = captured
		if size(ev) > evidenceBytes {
			// This pod and the ones after it don't fit.
			captured = captured[:len(captured)-1]
			omitted += len(pods) - i
			break
		}
	}
	ev["pods"] = captured
	ev["pods_omitted"] = float64(omitted)
	s, err := structpb.NewStruct(ev)
	if err != nil {
		return nil, fmt.Errorf("evidence: %w", err)
	}
	return Captured{Evidence: s}, nil
}

// Rollback has nothing to undo: capturing changed nothing.
func (r *CaptureEvidence) Rollback(context.Context, Undo) error { return nil }

// pods are the target's pods: the pod, read again and checked to be the one
// validated, or the deployment's first EvidencePods pods (by name) and how
// many more it has.
func (r *CaptureEvidence) pods(ctx context.Context, kind string, t Target) ([]corev1.Pod, int, error) {
	if kind == "pod" {
		p, err := r.cs.CoreV1().Pods(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
		if err != nil {
			return nil, 0, err
		}
		if err := same("pod", p, t); err != nil {
			return nil, 0, err
		}
		return []corev1.Pod{*p}, 0, nil
	}
	d, err := r.cs.AppsV1().Deployments(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
	if err != nil {
		return nil, 0, err
	}
	if err := same("deployment", d, t); err != nil {
		return nil, 0, err
	}
	if d.Spec.Selector == nil || (len(d.Spec.Selector.MatchLabels) == 0 && len(d.Spec.Selector.MatchExpressions) == 0) {
		return nil, 0, fmt.Errorf("deployment %s/%s has no usable selector", d.Namespace, d.Name)
	}
	sel := d.Spec.Selector.DeepCopy()
	if sel.MatchLabels == nil {
		sel.MatchLabels = map[string]string{}
	}
	sel.MatchLabels[PatientLabel] = t.Patient
	selector, err := metav1.LabelSelectorAsSelector(sel)
	if err != nil {
		return nil, 0, fmt.Errorf("deployment %s/%s: %w", d.Namespace, d.Name, err)
	}
	list, err := r.cs.CoreV1().Pods(t.Namespace).List(ctx, metav1.ListOptions{LabelSelector: selector.String(), Limit: maxPods})
	if err != nil {
		return nil, 0, err
	}
	pods := list.Items
	sort.Slice(pods, func(i, j int) bool { return pods[i].Name < pods[j].Name })
	if len(pods) <= EvidencePods {
		return pods, 0, nil
	}
	return pods[:EvidencePods], len(pods) - EvidencePods, nil
}

// policies are the namespace's NetworkPolicies, at most maxPolicies.
func (r *CaptureEvidence) policies(ctx context.Context, ns string) ([]networkPolicy, error) {
	list, err := r.cs.NetworkingV1().NetworkPolicies(ns).List(ctx, metav1.ListOptions{Limit: evidenceListedPolicies})
	if err != nil {
		return nil, err
	}
	out := make([]networkPolicy, 0, len(list.Items))
	for _, p := range list.Items {
		sel, err := metav1.LabelSelectorAsSelector(&p.Spec.PodSelector)
		spec, _ := json.Marshal(p.Spec)
		out = append(out, networkPolicy{name: p.Name, selector: sel, broken: err != nil, spec: string(spec)})
	}
	if list.Continue != "" {
		return out, fmt.Errorf("more than %d networkpolicies in %s: only the first were checked", evidenceListedPolicies, ns)
	}
	return out, nil
}

type networkPolicy struct {
	name     string
	selector labels.Selector
	broken   bool // a selector that doesn't parse: taken as selecting
	spec     string
}

// pod is one pod's evidence.
func (r *CaptureEvidence) pod(ctx context.Context, p corev1.Pod, policies []networkPolicy) map[string]any {
	spec, _ := json.Marshal(p.Spec)
	podLabels, _ := json.Marshal(p.Labels)
	out := map[string]any{
		"name":            cut(p.Name, EvidenceFieldBytes),
		"uid":             cut(string(p.UID), EvidenceFieldBytes),
		"node":            cut(p.Spec.NodeName, EvidenceFieldBytes),
		"phase":           cut(string(p.Status.Phase), EvidenceFieldBytes),
		"service_account": cut(p.Spec.ServiceAccountName, EvidenceFieldBytes),
		"labels":          cut(string(podLabels), EvidenceLabelsBytes),
		"spec":            cut(string(spec), EvidenceSpecBytes),
		"spec_truncated":  len(spec) > EvidenceSpecBytes,
	}
	if p.Status.StartTime != nil {
		out["started_at"] = p.Status.StartTime.UTC().Format(time.RFC3339)
	}

	statuses := append(append(append([]corev1.ContainerStatus{}, p.Status.InitContainerStatuses...), p.Status.ContainerStatuses...), p.Status.EphemeralContainerStatuses...)
	images := []any{}
	for _, s := range statuses {
		if len(images) == EvidenceStatuses {
			break
		}
		images = append(images, map[string]any{
			"container": cut(s.Name, EvidenceFieldBytes),
			"image":     cut(s.Image, EvidenceFieldBytes),
			"image_id":  cut(s.ImageID, EvidenceFieldBytes),
		})
	}
	out["images"] = images
	out["images_omitted"] = float64(len(statuses) - len(images))

	if r.logs {
		containers := []string{}
		for _, c := range p.Spec.Containers {
			containers = append(containers, c.Name)
		}
		for _, c := range p.Spec.EphemeralContainers {
			containers = append(containers, c.Name)
		}
		logs := []any{}
		for i, c := range containers {
			if i == EvidenceContainers {
				break
			}
			logs = append(logs, r.log(ctx, p, c))
		}
		out["logs"] = logs
		out["logs_omitted"] = float64(len(containers) - len(logs))
	}

	selecting := []any{}
	more := 0
	for _, np := range policies {
		if !np.broken && !np.selector.Matches(labels.Set(p.Labels)) {
			continue
		}
		if len(selecting) == EvidencePolicies {
			more++
			continue
		}
		selecting = append(selecting, map[string]any{
			"name":           cut(np.name, EvidenceFieldBytes),
			"spec":           cut(np.spec, EvidencePolicyBytes),
			"spec_truncated": len(np.spec) > EvidencePolicyBytes,
		})
	}
	out["network_policies"] = selecting
	out["network_policies_omitted"] = float64(more)
	return out
}

// log is the last EvidenceLogLines lines of one container's log, at most
// EvidenceLogBytes of them, redacted, or the error reading it.
func (r *CaptureEvidence) log(ctx context.Context, p corev1.Pod, container string) map[string]any {
	lines, limit := int64(EvidenceLogLines), int64(EvidenceLogBytes)
	raw, err := readLog(ctx, r.cs, p, &corev1.PodLogOptions{Container: container, TailLines: &lines, LimitBytes: &limit})
	out := map[string]any{"container": cut(container, EvidenceFieldBytes)}
	if err != nil {
		out["error"] = cut(err.Error(), evidenceErrorBytes)
		return out
	}
	out["lines"] = cut(redact(strings.ToValidUTF8(string(raw), "�")), EvidenceLogBytes)
	out["truncated"] = len(raw) >= EvidenceLogBytes
	return out
}

// readLog reads a container's log; a test replaces it (the fake clientset's
// logs are always "fake logs").
var readLog = func(ctx context.Context, cs kubernetes.Interface, p corev1.Pod, o *corev1.PodLogOptions) ([]byte, error) {
	return cs.CoreV1().Pods(p.Namespace).GetLogs(p.Name, o).DoRaw(ctx)
}

// Redacted replaces what redact takes out.
const Redacted = "[REDACTED]"

var (
	// A PEM block, to its END line or the end of the log (cut short).
	pemBlock = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*-----(?s:.*?)(?:-----END [A-Z0-9 ]*-----|\z)`)
	// An Authorization header's value, with or without its scheme.
	authorization = regexp.MustCompile(`(?i)(authorization["']?\s*[:=]\s*["']?)(?:(?:bearer|basic|token|digest|negotiate)\s+)?[^\s"',;&]+`)
	// A bearer or basic credential anywhere else.
	bearer = regexp.MustCompile(`(?i)\b(bearer|basic)(\s+)[A-Za-z0-9._~+/=-]{8,}`)
	// key=value, key: value, "key":"value" where the key names a secret.
	secretKV = regexp.MustCompile(`(?i)([a-z0-9_.-]*(?:password|passwd|pwd|token|secret|api[_-]?key|access[_-]?key|private[_-]?key|credentials?)[a-z0-9_.-]*["']?\s*[:=]\s*["']?)[^\s"',;&]+`)
)

// redact takes obvious secrets out of log text: PEM blocks, Authorization
// and bearer values, and the values of keys like password=, token=,
// secret=, api_key=. Best-effort: a secret in any other shape stays.
func redact(s string) string {
	s = pemBlock.ReplaceAllString(s, "-----"+Redacted+" PEM-----")
	s = authorization.ReplaceAllString(s, "${1}"+Redacted)
	s = bearer.ReplaceAllString(s, "${1}${2}"+Redacted)
	return secretKV.ReplaceAllString(s, "${1}"+Redacted)
}

// cut is s as valid UTF-8, at most n bytes, cut on a character boundary.
func cut(s string, n int) string {
	s = strings.ToValidUTF8(s, "�")
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

// size is the evidence's size as JSON; past any doubt if it can't encode.
func size(ev map[string]any) int {
	b, err := json.Marshal(ev)
	if err != nil {
		return evidenceBytes + 1
	}
	return len(b)
}
