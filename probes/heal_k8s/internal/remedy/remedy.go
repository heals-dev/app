// Package remedy holds the Kubernetes remedies heal-k8s can run: the closed
// catalogue it announces in Hello. A remedy only touches a workload that
// carries the treatment's patient label (heals.dev/patient) and lives in one
// of the namespaces configured for that patient (package patients). The label
// alone is not enough: anyone who can create objects in a namespace can set it.
package remedy

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/protobuf/types/known/structpb"
	appsv1 "k8s.io/api/apps/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"
)

// PatientLabel marks a workload as a patient.
const PatientLabel = detect.PatientLabel

// Remedy is one typed, validated action, as in HealCore.Remedy.
type Remedy interface {
	Describe() *healsv1.RemedyDescriptor
	// Validate checks params and the target; it changes nothing.
	Validate(ctx context.Context, patient string, params map[string]any) (Target, error)
	// Apply acts and returns what is needed to undo it.
	Apply(ctx context.Context, t Target) (Undo, error)
	// Rollback undoes an Apply. Forward-only remedies return ErrForwardOnly.
	Rollback(ctx context.Context, u Undo) error
}

// Noted is a remedy whose applied result carries a note: a limit of what it
// did that the incident should show next to "applied" (treat puts it in the
// result's detail).
type Noted interface {
	AppliedNote() string
}

// Captured is the Undo of a remedy that only reads (capture_evidence): what
// it captured goes to the healer with the result, and nothing is kept to
// undo, since nothing changed.
type Captured struct{ Evidence *structpb.Struct }

// Explained is an Undo that says what its Apply did, for the result's
// detail: quarantine_pod names the labels it took off, the record a person
// needs to put the pod back.
type Explained interface{ Note() string }

// Timed is a remedy whose steps may need longer than the executor's
// default deadline (an isolation waiting for its network plugin).
type Timed interface{ RunTimeout() time.Duration }

// Target is a validated object plus the remedy's own params. UID and
// Patient pin the object Validate checked: Apply and Rollback read it again
// by name and refuse it unless it is still that object (same UID) and still
// labelled for that patient.
type Target struct {
	Namespace, Name string
	UID             types.UID
	Patient         string
	Params          map[string]any
}

// targetOf is the Target for obj, which Validate found labelled for patient.
func targetOf(obj metav1.Object, patient string, params map[string]any) Target {
	return Target{Namespace: obj.GetNamespace(), Name: obj.GetName(), UID: obj.GetUID(), Patient: patient, Params: params}
}

// same refuses obj, read again by t's name, unless it is the object t was
// validated on: the same UID (not one deleted and made again under that
// name) and still labelled for t's patient.
func same(kind string, obj metav1.Object, t Target) error {
	if obj.GetUID() != t.UID || obj.GetLabels()[PatientLabel] != t.Patient || t.Patient == "" {
		return fmt.Errorf("%s %s/%s is not the one validated: replaced, or no longer labelled %s=%s", kind, t.Namespace, t.Name, PatientLabel, t.Patient)
	}
	return nil
}

// Undo is opaque to everything but the remedy that made it.
type Undo any

// ErrForwardOnly is returned by Rollback when there is nothing to undo with.
var ErrForwardOnly = errors.New("forward_only")

// Catalogue returns every remedy heal-k8s offers, by name. Each acts only in
// the namespaces ps configures for the treatment's patient. smoke_noop, which
// does nothing, is there only WithSmoke.
func Catalogue(cs kubernetes.Interface, ps patients.Set, opts ...Option) map[string]Remedy {
	var o options
	for _, opt := range opts {
		opt(&o)
	}
	all := []Remedy{&RollbackRollout{cs, ps}, &Scale{cs, ps}, &RestartRollout{cs, ps}, &SetFlag{cs, ps},
		&IsolateWorkload{cs: cs, ps: ps, cfg: o.isolation}, &IsolateWorkload{cs: cs, ps: ps, cfg: o.isolation, egressOnly: true},
		&QuarantinePod{cs, ps}, &CaptureEvidence{cs: cs, ps: ps, logs: o.evidenceLogs}, &RevertConfigMap{cs, ps}}
	if o.smoke {
		all = append(all, &SmokeNoop{ps: ps, log: o.smokeLog})
	}
	out := make(map[string]Remedy, len(all))
	for _, r := range all {
		out[r.Describe().GetName()] = r
	}
	return out
}

// Descriptors lists the catalogue for Hello, sorted by name.
func Descriptors(c map[string]Remedy) []*healsv1.RemedyDescriptor {
	out := make([]*healsv1.RemedyDescriptor, 0, len(c))
	for _, name := range sortedKeys(c) {
		out = append(out, c[name].Describe())
	}
	return out
}

// deployment resolves params["workload"] ("deployment/<name>", the signal
// source) to a deployment labelled for patient in one of the patient's
// configured namespaces: params["namespace"], which must be one of them, or
// the patient's only namespace.
func deployment(ctx context.Context, cs kubernetes.Interface, ps patients.Set, patient string, params map[string]any) (*appsv1.Deployment, error) {
	workload, _ := params["workload"].(string)
	kind, name, ok := strings.Cut(workload, "/")
	if !ok || kind != "deployment" || name == "" {
		return nil, fmt.Errorf("workload must be deployment/<name>, got %q", workload)
	}
	ns, err := namespace(ps, patient, params)
	if err != nil {
		return nil, err
	}
	// One Get by name, never a list of everything labelled for the patient.
	d, err := cs.AppsV1().Deployments(ns).Get(ctx, name, metav1.GetOptions{})
	if err != nil || d.Labels[PatientLabel] != patient || d.Namespace != ns {
		return nil, fmt.Errorf("no deployment %s/%s labelled %s=%s", ns, name, PatientLabel, patient)
	}
	return d, nil
}

// namespace is the one namespace a remedy may act in for patient: never an
// empty string, which the API reads as every namespace.
func namespace(ps patients.Set, patient string, params map[string]any) (string, error) {
	requested, _ := params["namespace"].(string)
	if v, ok := params["namespace"]; ok && v != nil {
		if _, isString := v.(string); !isString {
			return "", fmt.Errorf("params.namespace must be a string")
		}
	}
	return ps.Resolve(patient, requested)
}

func descriptor(name string, level uint32, rev healsv1.Reversibility, desc string) *healsv1.RemedyDescriptor {
	return &healsv1.RemedyDescriptor{
		Name: name, Domain: healsv1.Domain_DOMAIN_INFRA, Level: level, Reversibility: rev,
		BlastRadius: healsv1.BlastRadius_BLAST_RADIUS_APPLICATION, Description: desc,
	}
}
