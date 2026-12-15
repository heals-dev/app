// Package detect turns Kubernetes object changes into symptoms. Its
// functions are pure: each compares an old and a new object and returns what
// changed for the worse, so it is tested without a cluster. Quorum is the one
// piece with state: it decides whether a pod's symptom speaks for its
// Deployment, from what the Deployment's other pods report.
package detect

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"slices"
	"strings"
	"sync"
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

	// Vote is set when Source names a Deployment: the symptom then counts
	// for the Deployment only once Quorum has seen enough of its pods report
	// it, and otherwise for the pod alone. Nil for every other source.
	Vote *Vote
}

// Vote is one verified pod of a Deployment's current ReplicaSet reporting a
// symptom (Quorum).
type Vote struct {
	Pod        string // the pod's name, the source when there is no quorum
	PodUID     string
	ReplicaSet string // the UID of the current ReplicaSet
	Template   string // its pod-template-hash: which version of the pods
	Needed     int    // distinct pods needed: min(2, desired replicas)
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
//
// A pod of a ReplicaSet must also carry a name the ReplicaSet controller
// makes: the ReplicaSet's name and "-" (cut to 58 characters), then five
// characters of the Kubernetes random-name alphabet. This is a cheap extra
// bar, not a security boundary: whoever creates the pod chooses its name.
// And a pod of a Deployment must belong to its current ReplicaSet (the same
// deployment.kubernetes.io/revision).
//
// None of these checks can prove a pod was made by its controller: anyone who
// can create pods in the namespace can copy every field. So the source
// Workload returns for a Deployment's pod is only a claim; Quorum decides
// whether a symptom counts for the Deployment.
func Workload(pod *corev1.Pod, owners Owners) string {
	return workload(pod, owners).source
}

// owner is what workload confirms: the source, and, unless the source is the
// pod's own name, the owner's template; vote is set for a Deployment.
type owner struct {
	source string
	tmpl   *corev1.PodTemplateSpec
	vote   *Vote
}

// workload is Workload, with the template of the owner it names.
func workload(pod *corev1.Pod, owners Owners) owner {
	self := owner{source: "pod/" + pod.Name}
	ref := controller(pod.OwnerReferences)
	if ref == nil || owners == nil {
		return self
	}
	ns := pod.Namespace

	var o owner
	switch ref.Kind {
	case "ReplicaSet":
		rs, ok := owners.ReplicaSet(ns, ref.Name)
		if !ok || rs.UID != ref.UID || !selects(rs.Spec.Selector, pod.Labels) ||
			!ControllerMadeName(pod.Name, rs.Name) {
			return self
		}
		o = owner{source: "replicaset/" + rs.Name, tmpl: &rs.Spec.Template}
		if dref := controller(rs.OwnerReferences); dref != nil {
			if dref.Kind != "Deployment" {
				return self
			}
			d, ok := owners.Deployment(ns, dref.Name)
			if !ok || d.UID != dref.UID || !selects(d.Spec.Selector, rs.Spec.Template.Labels) ||
				!selects(d.Spec.Selector, pod.Labels) || !current(rs, d) {
				return self
			}
			o.source = "deployment/" + d.Name
			o.vote = &Vote{Pod: pod.Name, PodUID: string(pod.UID), ReplicaSet: string(rs.UID),
				Template: rs.Labels[appsv1.DefaultDeploymentUniqueLabelKey], Needed: needed(d)}
		}
	case "StatefulSet":
		ss, ok := owners.StatefulSet(ns, ref.Name)
		if !ok || ss.UID != ref.UID || !selects(ss.Spec.Selector, pod.Labels) {
			return self
		}
		o = owner{source: "statefulset/" + ss.Name, tmpl: &ss.Spec.Template}
	case "DaemonSet":
		ds, ok := owners.DaemonSet(ns, ref.Name)
		if !ok || ds.UID != ref.UID || !selects(ds.Spec.Selector, pod.Labels) {
			return self
		}
		o = owner{source: "daemonset/" + ds.Name, tmpl: &ds.Spec.Template}
	default:
		return self
	}
	if !runsTemplate(pod, o.tmpl) {
		return self
	}
	return o
}

// RevisionAnnotation is the annotation the Deployment controller keeps on a
// Deployment and on each of its ReplicaSets.
const RevisionAnnotation = "deployment.kubernetes.io/revision"

// current reports whether rs is d's current ReplicaSet.
func current(rs *appsv1.ReplicaSet, d *appsv1.Deployment) bool {
	r := rs.Annotations[RevisionAnnotation]
	return r != "" && r == d.Annotations[RevisionAnnotation]
}

// needed is how many distinct pods must report a symptom for it to count for
// d: min(2, desired replicas). A one-replica Deployment has only one pod to
// report, so one verified pod is enough there.
func needed(d *appsv1.Deployment) int {
	replicas := int32(1)
	if d.Spec.Replicas != nil {
		replicas = *d.Spec.Replicas
	}
	return int(max(1, min(2, replicas)))
}

// randomNameChars is the alphabet of the suffix Kubernetes adds to a
// generateName (k8s.io/apimachinery/pkg/util/rand): no vowels, no 0, 1 or 3.
const randomNameChars = "bcdfghjklmnpqrstvwxz2456789"

// ControllerMadeName reports whether pod is a name the ReplicaSet controller
// would give a pod of ReplicaSet rs: generateName rs+"-", cut to 58
// characters, followed by 5 random characters. Anyone creating a pod can pick
// such a name, so it raises the bar but proves nothing.
func ControllerMadeName(pod, rs string) bool {
	base := rs + "-"
	if len(base) > 58 {
		base = base[:58]
	}
	suffix, ok := strings.CutPrefix(pod, base)
	if !ok || len(suffix) != 5 {
		return false
	}
	for _, c := range []byte(suffix) {
		if !strings.ContainsRune(randomNameChars, rune(c)) {
			return false
		}
	}
	return true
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
		if SpecDigest(pod.Spec.Containers[i]) != SpecDigest(want) {
			return false
		}
	}
	return true
}

// digestPrefix starts a SpecDigest.
const digestPrefix = "heals-sha256:"

// SpecDigest is a fixed-size digest of a container's image, command and
// args, so the caches can keep it in place of them, whatever their size
// (Digested); runsTemplate compares digests. A container already Digested
// gives its digest back. The API refuses a container without an image, so
// no container read from it looks Digested.
func SpecDigest(c corev1.Container) string {
	if c.Image == "" && len(c.Args) == 0 && len(c.Command) == 1 &&
		strings.HasPrefix(c.Command[0], digestPrefix) && len(c.Command[0]) == len(digestPrefix)+2*sha256.Size {
		return c.Command[0]
	}
	h := sha256.New()
	field := func(s string) {
		_ = binary.Write(h, binary.BigEndian, uint64(len(s)))
		h.Write([]byte(s))
	}
	list := func(l []string) {
		_ = binary.Write(h, binary.BigEndian, uint64(len(l)))
		for _, s := range l {
			field(s)
		}
	}
	field(c.Image)
	list(c.Command)
	list(c.Args)
	return digestPrefix + hex.EncodeToString(h.Sum(nil))
}

// Digested is c reduced to its name and its SpecDigest (in Command).
func Digested(c corev1.Container) corev1.Container {
	return corev1.Container{Name: c.Name, Command: []string{SpecDigest(c)}}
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

	// A pod being deleted fails its readiness probe as it drains: that is
	// the deletion, not a symptom, and must never count towards its
	// Deployment's quorum (deleting pods would be enough to reach it).
	terminating := pod.DeletionTimestamp != nil
	if old != nil && !terminating && pod.Status.Phase == corev1.PodRunning && ready(old) && !ready(pod) {
		s := base
		s.Kind, s.Subject, s.Severity, s.Reason = "vital", "readiness", "warning", "NotReady"
		out = append(out, s)
	}

	if len(out) > 0 {
		self := "pod/" + pod.Name
		o := workload(pod, owners)
		for i := range out {
			out[i].Source = o.source
			if terminating {
				// Whatever a pod being deleted reports speaks only for it.
				out[i].Source = self
			} else if o.tmpl != nil && !speaksForOwner(out[i], pod, o.tmpl) {
				out[i].Source = self
			} else if o.vote != nil {
				v := *o.vote
				out[i].Vote = &v
			}
		}
	}
	return out
}

// QuorumWindow is how long a pod's report of a symptom counts towards its
// Deployment's quorum.
const QuorumWindow = 10 * time.Minute

const (
	quorumKeys     = 1024 // (deployment, replicaset, kind, subject) tracked per patient
	quorumPatients = 1024 // patients with questions open
	quorumBallots  = 2    // the most a quorum needs (Vote.Needed)
)

// Quorum decides whether a pod's symptom counts for its Deployment. Whoever
// can create pods in a namespace can copy any field of a Deployment's pods,
// so no single pod is trusted to speak for the Deployment: a symptom counts
// for it, and can drive a Deployment remedy such as a rollout undo, only once
// at least Vote.Needed (min(2, desired replicas)) distinct verified pods of
// its current ReplicaSet have reported it (same kind and subject) within the
// window. Until then the symptom counts for the reporting pod alone. A
// one-replica Deployment needs one pod. The ReplicaSet controller deletes
// pods beyond its replica count that it owns, so forged copies don't last;
// and a rollout that stalls on crashing pods is reported from the
// Deployment's own status (DeploymentSymptoms), which pods can't forge.
//
// This does not make a namespace's pod creators untrusted: heals treats the
// right to create pods in a patient's namespace as authority over that
// patient. Quorum only keeps one stray pod from speaking for the Deployment.
//
// Each patient has a table of its own, of at most quorumKeys questions: a
// full table makes room within that patient only, so one patient's pods
// can't push out another patient's ballots. Only verified pods of a
// configured patient's Deployments vote, so patients are few; past
// quorumPatients tables with live ballots, a new patient's symptoms count
// for their pods alone.
type Quorum struct {
	window time.Duration

	mu    sync.Mutex
	votes map[string]map[quorumKey][]ballot // by patient
}

type quorumKey struct{ ns, source, replicaSet, kind, subject string }

type ballot struct {
	pod string
	at  time.Time
}

// NewQuorum returns a quorum whose reports count for window.
func NewQuorum(window time.Duration) *Quorum {
	return &Quorum{window: window, votes: map[string]map[quorumKey][]ballot{}}
}

// Count records s's vote, if it has one, and returns s as it counts: with the
// Deployment as its source once the quorum is reached, else with the pod's
// own name. The returned symptom carries no vote.
func (q *Quorum) Count(s Symptom) Symptom {
	v := s.Vote
	if v == nil {
		return s
	}
	s.Vote = nil
	id := v.PodUID
	if id == "" {
		id = v.Pod
	}

	q.mu.Lock()
	defer q.mu.Unlock()
	votes := q.table(s.Patient, s.At)
	if votes == nil {
		s.Source = "pod/" + v.Pod
		return s
	}
	key := quorumKey{s.Namespace, s.Source, v.ReplicaSet, s.Kind, s.Subject}
	ballots, known := votes[key]
	ballots = slices.DeleteFunc(slices.Clone(ballots), func(b ballot) bool {
		return b.pod == id || s.At.Sub(b.at) >= q.window
	})
	ballots = append(ballots, ballot{pod: id, at: s.At})
	if len(ballots) > quorumBallots {
		ballots = ballots[len(ballots)-quorumBallots:]
	}
	if !known && len(votes) >= quorumKeys {
		q.evict(votes, s.At)
	}
	votes[key] = ballots

	if len(ballots) < v.Needed {
		s.Source = "pod/" + v.Pod
	} else if v.Template != "" {
		// The version of the pods is part of the problem: a crash of a new
		// rollout is a new incident (seen on a pilot: a bad deploy right
		// after an outage joined the outage's incident, already treated),
		// and the same bad version deployed again is the same problem.
		s.Subject += "@" + v.Template
	}
	return s
}

// table is patient's vote table, made if need be; nil when there are
// quorumPatients tables with live ballots already. Called with q.mu held.
func (q *Quorum) table(patient string, now time.Time) map[quorumKey][]ballot {
	if votes, ok := q.votes[patient]; ok {
		return votes
	}
	if len(q.votes) >= quorumPatients {
		for p, votes := range q.votes {
			q.expire(votes, now)
			if len(votes) == 0 {
				delete(q.votes, p)
			}
		}
		if len(q.votes) >= quorumPatients {
			return nil
		}
	}
	votes := map[quorumKey][]ballot{}
	q.votes[patient] = votes
	return votes
}

// expire drops the keys of votes whose ballots have all expired. Called with
// q.mu held.
func (q *Quorum) expire(votes map[quorumKey][]ballot, now time.Time) {
	for k, bs := range votes {
		if now.Sub(bs[len(bs)-1].at) >= q.window {
			delete(votes, k)
		}
	}
}

// evict drops one patient's keys whose ballots have all expired, or the one
// with the oldest latest ballot if none has. Called with q.mu held.
func (q *Quorum) evict(votes map[quorumKey][]ballot, now time.Time) {
	q.expire(votes, now)
	if len(votes) < quorumKeys {
		return
	}
	var oldest quorumKey
	var at time.Time
	for k, bs := range votes {
		if last := bs[len(bs)-1].at; at.IsZero() || last.Before(at) {
			oldest, at = k, last
		}
	}
	delete(votes, oldest)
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

// StuckEvery is how often a rollout that stays stuck is reported again
// (StillStuck): the healer reads a stuck rollout as degraded only from
// signals in its healing window, and an approval may come long after the
// first report.
const StuckEvery = 30 * time.Second

// StillStuck reports again each deployment whose rollout is still stuck.
func StillStuck(ds []*appsv1.Deployment, now time.Time) []Symptom {
	var out []Symptom
	for _, d := range ds {
		out = append(out, DeploymentSymptoms(nil, d, now)...)
	}
	return out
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
		Data:      map[string]any{"revision": d.Annotations[RevisionAnnotation]},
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
