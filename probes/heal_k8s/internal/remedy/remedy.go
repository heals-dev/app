// Package remedy holds the Kubernetes remedies heal-k8s can run: the closed
// catalogue it announces in Hello. A remedy only touches a workload that
// carries the treatment's patient label (heals.dev/patient), so a treatment
// for one patient can never reach another's.
package remedy

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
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

// Catalogue returns every remedy heal-k8s offers, by name.
func Catalogue(cs kubernetes.Interface) map[string]Remedy {
	all := []Remedy{&RollbackRollout{cs}, &Scale{cs}, &RestartRollout{cs}, &SetFlag{cs}}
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
// source) to a deployment labelled for patient. params["namespace"] narrows
// the search; without it the name must be unique among the patient's
// deployments.
func deployment(ctx context.Context, cs kubernetes.Interface, patient string, params map[string]any) (*appsv1.Deployment, error) {
	workload, _ := params["workload"].(string)
	kind, name, ok := strings.Cut(workload, "/")
	if !ok || kind != "deployment" || name == "" {
		return nil, fmt.Errorf("workload must be deployment/<name>, got %q", workload)
	}
	ns, _ := params["namespace"].(string)
	list, err := cs.AppsV1().Deployments(ns).List(ctx, metav1.ListOptions{LabelSelector: PatientLabel + "=" + patient})
	if err != nil {
		return nil, err
	}
	var found []appsv1.Deployment
	for _, d := range list.Items {
		if d.Name == name {
			found = append(found, d)
		}
	}
	switch len(found) {
	case 0:
		return nil, fmt.Errorf("no deployment %q labelled %s=%s", name, PatientLabel, patient)
	case 1:
		return &found[0], nil
	}
	return nil, fmt.Errorf("deployment %q is in several namespaces: give params.namespace", name)
}

func descriptor(name string, level uint32, rev healsv1.Reversibility, desc string) *healsv1.RemedyDescriptor {
	return &healsv1.RemedyDescriptor{
		Name: name, Domain: healsv1.Domain_DOMAIN_INFRA, Level: level, Reversibility: rev,
		BlastRadius: healsv1.BlastRadius_BLAST_RADIUS_APPLICATION, Description: desc,
	}
}
