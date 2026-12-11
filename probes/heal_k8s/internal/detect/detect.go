// Package detect turns Kubernetes object changes into symptoms. It is pure:
// every function compares an old and a new object and returns what changed
// for the worse, so it is tested without a cluster.
package detect

import (
	"fmt"
	"slices"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
)

// PatientLabel opts a workload in: only objects with this label are watched,
// and its value is the patient name.
const PatientLabel = "heals.dev/patient"

// Symptom is one thing that went wrong, before it becomes a protocol signal.
type Symptom struct {
	Patient   string
	Namespace string
	Kind      string // a HealCore signal kind: crash, vital, ...
	Source    string // the workload, e.g. "deployment/checkout"
	Subject   string // e.g. "container/app", "readiness", "rollout"
	Severity  string // debug, info, warning, error, critical
	Reason    string // e.g. "OOMKilled", "CrashLoopBackOff"
	Data      map[string]any
	At        time.Time
}

// startFailures are waiting reasons that mean a container can't start at all.
var startFailures = map[string]bool{
	"ImagePullBackOff":           true,
	"ErrImagePull":               true,
	"CreateContainerConfigError": true,
	"InvalidImageName":           true,
}

// Patient returns the patient a labelled object belongs to.
func Patient(labels map[string]string) (string, bool) {
	p, ok := labels[PatientLabel]
	return p, ok && p != ""
}

// Owners looks up the objects a pod's controller chain names, so the chain is
// checked against what the API holds rather than what the pod's creator
// wrote: owner references and labels are set by whoever creates the pod.
// A lookup returns false when the object doesn't exist (or can't be read).
type Owners interface {
	ReplicaSet(namespace, name string) (*appsv1.ReplicaSet, bool)
	Deployment(namespace, name string) (*appsv1.Deployment, bool)
	StatefulSet(namespace, name string) (*appsv1.StatefulSet, bool)
	DaemonSet(namespace, name string) (*appsv1.DaemonSet, bool)
}

// Workload names the stable owner of a pod, so every replica's problem shares
// one fingerprint, but only an owner the API confirms: "deployment/x" when the
// pod's controller is a ReplicaSet with that UID that selects the pod, itself
// controlled by Deployment x with the UID it names, selecting the ReplicaSet's
// pods; "replicaset/x", "statefulset/x" or "daemonset/x" when that controller
// exists with the UID named and selects the pod. Anything else, a bare pod
// included, is "pod/<name>": a source no rollout remedy can target, so a pod
// that names someone else's workload can't get it rolled back.
//
// The UID and the labels are copied as easily as they are read, so the pod
// must also run its owner's template: every container of the template, by
// name, with the same image, command and args. A pod made to crash with
// another image or command keeps its own name. (PodSymptoms goes further: a
// container the template doesn't have speaks only for the pod.)
func Workload(pod *corev1.Pod, owners Owners) string {
	source, _ := workload(pod, owners)
	return source
}

// workload is Workload, with the template of the owner it names (nil for the
// pod's own name).
func workload(pod *corev1.Pod, owners Owners) (string, *corev1.PodTemplateSpec) {
	self := "pod/" + pod.Name
	ref := controller(pod.OwnerReferences)
	if ref == nil || owners == nil {
		return self, nil
	}
	ns := pod.Namespace

	var source string
	var tmpl *corev1.PodTemplateSpec
	switch ref.Kind {
	case "ReplicaSet":
		rs, ok := owners.ReplicaSet(ns, ref.Name)
		if !ok || rs.UID != ref.UID || !selects(rs.Spec.Selector, pod.Labels) {
			return self, nil
		}
		source, tmpl = "replicaset/"+rs.Name, &rs.Spec.Template
		if dref := controller(rs.OwnerReferences); dref != nil {
			if dref.Kind != "Deployment" {
				return self, nil
			}
			d, ok := owners.Deployment(ns, dref.Name)
			if !ok || d.UID != dref.UID || !selects(d.Spec.Selector, rs.Spec.Template.Labels) ||
				!selects(d.Spec.Selector, pod.Labels) {
				return self, nil
			}
			source = "deployment/" + d.Name
		}
	case "StatefulSet":
		ss, ok := owners.StatefulSet(ns, ref.Name)
		if !ok || ss.UID != ref.UID || !selects(ss.Spec.Selector, pod.Labels) {
			return self, nil
		}
		source, tmpl = "statefulset/"+ss.Name, &ss.Spec.Template
	case "DaemonSet":
		ds, ok := owners.DaemonSet(ns, ref.Name)
		if !ok || ds.UID != ref.UID || !selects(ds.Spec.Selector, pod.Labels) {
			return self, nil
		}
		source, tmpl = "daemonset/"+ds.Name, &ds.Spec.Template
	default:
		return self, nil
	}
	if !runsTemplate(pod, tmpl) {
		return self, nil
	}
	return source, tmpl
}

// runsTemplate reports whether every container of the template runs in the
// pod, by name, with the same image, command and args. A template without
// containers confirms nothing.
func runsTemplate(pod *corev1.Pod, tmpl *corev1.PodTemplateSpec) bool {
	if len(tmpl.Spec.Containers) == 0 {
		return false
	}
	for _, want := range tmpl.Spec.Containers {
		i := slices.IndexFunc(pod.Spec.Containers, func(c corev1.Container) bool { return c.Name == want.Name })
		if i < 0 {
			return false
		}
		got := pod.Spec.Containers[i]
		if got.Image != want.Image || !slices.Equal(got.Command, want.Command) || !slices.Equal(got.Args, want.Args) {
			return false
		}
	}
	return true
}

// fromTemplate reports whether container name is one of the template's.
func fromTemplate(tmpl *corev1.PodTemplateSpec, name string) bool {
	return slices.ContainsFunc(tmpl.Spec.Containers, func(c corev1.Container) bool { return c.Name == name })
}

// speaksForOwner reports whether symptom s of pod comes from its owner's
// template: a container symptom from one of the template's containers, or
// lost readiness while every container that isn't ready is one of them.
// Anything else (a container added to the pod) speaks only for the pod.
func speaksForOwner(s Symptom, pod *corev1.Pod, tmpl *corev1.PodTemplateSpec) bool {
	if name, ok := strings.CutPrefix(s.Subject, "container/"); ok {
		return fromTemplate(tmpl, name)
	}
	for _, cs := range pod.Status.ContainerStatuses {
		if !cs.Ready && !fromTemplate(tmpl, cs.Name) {
			return false
		}
	}
	return true
}

func controller(refs []metav1.OwnerReference) *metav1.OwnerReference {
	for i := range refs {
		if refs[i].Controller != nil && *refs[i].Controller {
			return &refs[i]
		}
	}
	return nil
}

// selects reports whether a non-empty selector matches the labels. An empty
// selector matches everything, so it confirms nothing.
func selects(sel *metav1.LabelSelector, l map[string]string) bool {
	if sel == nil || (len(sel.MatchLabels) == 0 && len(sel.MatchExpressions) == 0) {
		return false
	}
	s, err := metav1.LabelSelectorAsSelector(sel)
	return err == nil && s.Matches(labels.Set(l))
}

// PodSymptoms compares a pod before and after a change. old is nil when the
// pod is first seen: then only its current state counts, never past restarts.
// The source is the pod's workload as owners confirms it (Workload), looked up
// only when there is a symptom.
func PodSymptoms(old, pod *corev1.Pod, owners Owners, now time.Time) []Symptom {
	patient, ok := Patient(pod.Labels)
	if !ok {
		return nil
	}
	base := Symptom{Patient: patient, Namespace: pod.Namespace, At: now}
	var out []Symptom

	before := map[string]corev1.ContainerStatus{}
	if old != nil {
		for _, cs := range old.Status.ContainerStatuses {
			before[cs.Name] = cs
		}
	}

	for _, cs := range pod.Status.ContainerStatuses {
		prev, seen := before[cs.Name]
		subject := "container/" + cs.Name

		switch {
		case seen && cs.RestartCount > prev.RestartCount:
			out = append(out, restarted(base, subject, cs))
		case old == nil && waiting(cs) == "CrashLoopBackOff":
			s := base
			s.Kind, s.Subject, s.Severity, s.Reason = "crash", subject, "error", "CrashLoopBackOff"
			s.Data = map[string]any{"restart_count": cs.RestartCount}
			out = append(out, s)
		}

		if reason := waiting(cs); startFailures[reason] && (!seen || waiting(prev) != reason) {
			s := base
			s.Kind, s.Subject, s.Severity, s.Reason = "vital", subject, "error", reason
			s.Data = map[string]any{"image": cs.Image}
			out = append(out, s)
		}
	}

	if old != nil && pod.Status.Phase == corev1.PodRunning && ready(old) && !ready(pod) {
		s := base
		s.Kind, s.Subject, s.Severity, s.Reason = "vital", "readiness", "warning", "NotReady"
		out = append(out, s)
	}

	if len(out) > 0 {
		self := "pod/" + pod.Name
		source, tmpl := workload(pod, owners)
		for i := range out {
			out[i].Source = source
			if tmpl != nil && !speaksForOwner(out[i], pod, tmpl) {
				out[i].Source = self
			}
		}
	}
	return out
}

func restarted(base Symptom, subject string, cs corev1.ContainerStatus) Symptom {
	s := base
	s.Kind, s.Subject, s.Severity, s.Reason = "crash", subject, "error", "Restarted"
	s.Data = map[string]any{"restart_count": cs.RestartCount}
	if t := cs.LastTerminationState.Terminated; t != nil {
		s.Reason = t.Reason
		s.Data["exit_code"] = t.ExitCode
		if t.Reason == "OOMKilled" {
			s.Data["oom"] = true
		}
	}
	return s
}

func waiting(cs corev1.ContainerStatus) string {
	if cs.State.Waiting != nil {
		return cs.State.Waiting.Reason
	}
	return ""
}

func ready(pod *corev1.Pod) bool {
	for _, c := range pod.Status.Conditions {
		if c.Type == corev1.PodReady {
			return c.Status == corev1.ConditionTrue
		}
	}
	return false
}

// DeploymentSymptoms reports a rollout that has stopped making progress.
func DeploymentSymptoms(old, d *appsv1.Deployment, now time.Time) []Symptom {
	patient, ok := Patient(d.Labels)
	if !ok {
		patient, ok = Patient(d.Spec.Template.Labels)
	}
	if !ok || !stuck(d) || (old != nil && stuck(old)) {
		return nil
	}
	return []Symptom{{
		Patient:   patient,
		Namespace: d.Namespace,
		Kind:      "vital",
		Source:    "deployment/" + d.Name,
		Subject:   "rollout",
		Severity:  "error",
		Reason:    "ProgressDeadlineExceeded",
		Data:      map[string]any{"revision": d.Annotations["deployment.kubernetes.io/revision"]},
		At:        now,
	}}
}

func stuck(d *appsv1.Deployment) bool {
	for _, c := range d.Status.Conditions {
		if c.Type == appsv1.DeploymentProgressing && c.Reason == "ProgressDeadlineExceeded" {
			return true
		}
	}
	return false
}

// String is a short, log-friendly form.
func (s Symptom) String() string {
	return fmt.Sprintf("%s %s/%s %s %s %s", s.Patient, s.Namespace, s.Source, s.Subject, s.Kind, s.Reason)
}
