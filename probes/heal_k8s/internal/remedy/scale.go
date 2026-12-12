package remedy

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

// MaxReplicas bounds what a treatment may scale to.
const MaxReplicas = 50

// Scale sets a deployment's replicas (params.replicas, 0 to MaxReplicas).
// Reversible: the undo restores the previous count.
type Scale struct {
	cs kubernetes.Interface
	ps patients.Set
}

func (s *Scale) Describe() *healsv1.RemedyDescriptor {
	return descriptor("scale", 2, healsv1.Reversibility_REVERSIBILITY_REVERSIBLE,
		"Set a deployment's replica count.")
}

func (s *Scale) Validate(ctx context.Context, patient string, params map[string]any) (Target, error) {
	// JSON numbers arrive as floats.
	n, ok := params["replicas"].(float64)
	if !ok || n != float64(int32(n)) || n < 0 || n > MaxReplicas {
		return Target{}, fmt.Errorf("replicas must be a whole number from 0 to %d", MaxReplicas)
	}
	d, err := deployment(ctx, s.cs, s.ps, patient, params)
	if err != nil {
		return Target{}, err
	}
	return targetOf(d, patient, map[string]any{"replicas": int32(n)}), nil
}

func (s *Scale) Apply(ctx context.Context, t Target) (Undo, error) {
	want, ok := t.Params["replicas"].(int32)
	if !ok {
		return nil, errors.New("not a scale target")
	}
	d, err := s.cs.AppsV1().Deployments(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	if err := same("deployment", d, t); err != nil {
		return nil, err
	}
	was := int32(1)
	if d.Spec.Replicas != nil {
		was = *d.Spec.Replicas
	}
	d.Spec.Replicas = &want
	if _, err := s.cs.AppsV1().Deployments(t.Namespace).Update(ctx, d, metav1.UpdateOptions{}); err != nil {
		return nil, err
	}
	return scaleUndo{t, was, want}, nil
}

func (s *Scale) Rollback(ctx context.Context, u Undo) error {
	undo, ok := u.(scaleUndo)
	if !ok {
		return errors.New("not a scale undo")
	}
	d, err := s.cs.AppsV1().Deployments(undo.t.Namespace).Get(ctx, undo.t.Name, metav1.GetOptions{})
	if err != nil {
		return err
	}
	if err := same("deployment", d, undo.t); err != nil {
		return err
	}
	// Someone (or an autoscaler) scaled it since: their count stays.
	if d.Spec.Replicas == nil || *d.Spec.Replicas != undo.set {
		return fmt.Errorf("deployment %s/%s was scaled again since; not undone", undo.t.Namespace, undo.t.Name)
	}
	d.Spec.Replicas = &undo.replicas
	_, err = s.cs.AppsV1().Deployments(undo.t.Namespace).Update(ctx, d, metav1.UpdateOptions{})
	return err
}

type scaleUndo struct {
	t        Target
	replicas int32 // before
	set      int32 // what Apply set
}

func sortedKeys[V any](m map[string]V) []string { return slices.Sorted(maps.Keys(m)) }
