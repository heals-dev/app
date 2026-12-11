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

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	appsv1 "k8s.io/api/apps/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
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

// Target is a validated deployment plus the remedy's own params.
type Target struct {
	Namespace, Name string
	Params          map[string]any
}

// Undo is opaque to everything but the remedy that made it.
type Undo any

// ErrForwardOnly is returned by Rollback when there is nothing to undo with.
var ErrForwardOnly = errors.New("forward_only")

// Catalogue returns every remedy heal-k8s offers, by name. Each acts only in
// the namespaces ps configures for the treatment's patient.
func Catalogue(cs kubernetes.Interface, ps patients.Set, opts ...Option) map[string]Remedy {
	var o options
	for _, opt := range opts {
		opt(&o)
	}
	all := []Remedy{&RollbackRollout{cs, ps}, &Scale{cs, ps}, &RestartRollout{cs, ps}, &SetFlag{cs, ps}, &IsolateWorkload{cs, ps, o.isolation}}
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
	list, err := cs.AppsV1().Deployments(ns).List(ctx, metav1.ListOptions{LabelSelector: PatientLabel + "=" + patient})
	if err != nil {
		return nil, err
	}
	for _, d := range list.Items {
		if d.Name == name && d.Namespace == ns {
			return &d, nil
		}
	}
	return nil, fmt.Errorf("no deployment %s/%s labelled %s=%s", ns, name, PatientLabel, patient)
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
