package remedy

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

// DefaultFlagKey is the ConfigMap data key flagd reads by convention.
const DefaultFlagKey = "flags.flagd.json"

// SetFlag changes one feature flag in a flagd flag definition stored in a
// ConfigMap labelled for the patient (the common "flagd with a ConfigMap"
// setup; OpenFeature clients read the result through flagd). It sets the
// flag's defaultVariant (params.variant) and/or its state (params.state,
// ENABLED or DISABLED). Every other flag and field is left as it was.
// Reversible: the undo puts the previous defaultVariant and state back.
//
// Params: configmap, namespace (optional), key (default flags.flagd.json),
// flag, and variant and/or state.
type SetFlag struct {
	cs kubernetes.Interface
	ps patients.Set
}

func (s *SetFlag) Describe() *healsv1.RemedyDescriptor {
	return &healsv1.RemedyDescriptor{
		Name: "set_flag", Domain: healsv1.Domain_DOMAIN_APP, Level: 2,
		Reversibility: healsv1.Reversibility_REVERSIBILITY_REVERSIBLE,
		BlastRadius:   healsv1.BlastRadius_BLAST_RADIUS_APPLICATION,
		Description:   "Set a feature flag's variant or state in a flagd ConfigMap.",
	}
}

// flagChange is what Validate settles: where the flag lives and what to set.
type flagChange struct {
	key, flag, variant, state string
}

func (s *SetFlag) Validate(ctx context.Context, patient string, params map[string]any) (Target, error) {
	cm, err := configMap(ctx, s.cs, s.ps, patient, params)
	if err != nil {
		return Target{}, err
	}
	ch := flagChange{key: DefaultFlagKey}
	if k, ok := params["key"].(string); ok && k != "" {
		ch.key = k
	}
	ch.flag, _ = params["flag"].(string)
	ch.variant, _ = params["variant"].(string)
	ch.state, _ = params["state"].(string)
	if ch.flag == "" {
		return Target{}, errors.New("params.flag is required")
	}
	if ch.variant == "" && ch.state == "" {
		return Target{}, errors.New("give params.variant, params.state, or both")
	}
	if ch.state != "" && ch.state != "ENABLED" && ch.state != "DISABLED" {
		return Target{}, fmt.Errorf("state must be ENABLED or DISABLED, got %q", ch.state)
	}
	_, flag, err := readFlag(cm, ch.key, ch.flag)
	if err != nil {
		return Target{}, err
	}
	if ch.variant != "" {
		var variants map[string]json.RawMessage
		if err := json.Unmarshal(flag["variants"], &variants); err != nil {
			return Target{}, fmt.Errorf("flag %q has no variants", ch.flag)
		}
		if _, ok := variants[ch.variant]; !ok {
			return Target{}, fmt.Errorf("flag %q has no variant %q", ch.flag, ch.variant)
		}
	}
	return targetOf(cm, patient, map[string]any{"change": ch}), nil
}

func (s *SetFlag) Apply(ctx context.Context, t Target) (Undo, error) {
	ch, ok := t.Params["change"].(flagChange)
	if !ok {
		return nil, errors.New("not a set_flag target")
	}
	cm, err := s.cs.CoreV1().ConfigMaps(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	if err := same("configmap", cm, t); err != nil {
		return nil, err
	}
	set := map[string]json.RawMessage{}
	if ch.variant != "" {
		set["defaultVariant"] = mustJSON(ch.variant)
	}
	if ch.state != "" {
		set["state"] = mustJSON(ch.state)
	}
	before, err := s.write(ctx, cm, ch.key, ch.flag, set)
	if err != nil {
		return nil, err
	}
	return flagUndo{t: t, key: ch.key, flag: ch.flag, before: before, set: set}, nil
}

func (s *SetFlag) Rollback(ctx context.Context, u Undo) error {
	undo, ok := u.(flagUndo)
	if !ok {
		return errors.New("not a set_flag undo")
	}
	cm, err := s.cs.CoreV1().ConfigMaps(undo.t.Namespace).Get(ctx, undo.t.Name, metav1.GetOptions{})
	if err != nil {
		return err
	}
	if err := same("configmap", cm, undo.t); err != nil {
		return err
	}
	// Only what this remedy set is put back: a field someone changed since
	// is theirs now.
	_, flag, err := readFlag(cm, undo.key, undo.flag)
	if err != nil {
		return err
	}
	for field, value := range undo.set {
		if !sameJSON(flag[field], value) {
			return fmt.Errorf("flag %q: %s changed since it was set; not undone", undo.flag, field)
		}
	}
	_, err = s.write(ctx, cm, undo.key, undo.flag, undo.before)
	return err
}

func sameJSON(a, b json.RawMessage) bool {
	var x, y any
	if json.Unmarshal(a, &x) != nil || json.Unmarshal(b, &y) != nil {
		return false
	}
	return reflect.DeepEqual(x, y)
}

// flagUndo holds the fields as they were; a nil value means the field was
// absent and is removed again.
type flagUndo struct {
	t         Target
	key, flag string
	before    map[string]json.RawMessage
	set       map[string]json.RawMessage // what Apply set, checked before the undo
}

// write sets fields on one flag (nil removes the field) and returns what
// those fields held before. Everything else in the document is kept.
func (s *SetFlag) write(ctx context.Context, cm *corev1.ConfigMap, key, name string, set map[string]json.RawMessage) (map[string]json.RawMessage, error) {
	doc, flag, err := readFlag(cm, key, name)
	if err != nil {
		return nil, err
	}
	before := map[string]json.RawMessage{}
	for field, value := range set {
		before[field] = flag[field] // nil when absent
		if value == nil {
			delete(flag, field)
		} else {
			flag[field] = value
		}
	}
	var flags map[string]json.RawMessage
	_ = json.Unmarshal(doc["flags"], &flags)
	flags[name] = mustJSON(flag)
	doc["flags"] = mustJSON(flags)
	cm.Data[key] = string(mustJSONIndent(doc))
	if _, err := s.cs.CoreV1().ConfigMaps(cm.Namespace).Update(ctx, cm, metav1.UpdateOptions{}); err != nil {
		return nil, err
	}
	return before, nil
}

// readFlag parses the flag document and returns it with the named flag.
func readFlag(cm *corev1.ConfigMap, key, name string) (map[string]json.RawMessage, map[string]json.RawMessage, error) {
	raw, ok := cm.Data[key]
	if !ok {
		return nil, nil, fmt.Errorf("configmap %s/%s has no key %q", cm.Namespace, cm.Name, key)
	}
	var doc map[string]json.RawMessage
	if err := json.Unmarshal([]byte(raw), &doc); err != nil {
		return nil, nil, fmt.Errorf("%s is not valid JSON: %w", key, err)
	}
	var flags map[string]json.RawMessage
	if err := json.Unmarshal(doc["flags"], &flags); err != nil || flags == nil {
		return nil, nil, fmt.Errorf("%s has no flags object", key)
	}
	var flag map[string]json.RawMessage
	if err := json.Unmarshal(flags[name], &flag); err != nil || flag == nil {
		return nil, nil, fmt.Errorf("no flag %q in %s", name, key)
	}
	return doc, flag, nil
}

// configMap resolves params.configmap to a ConfigMap labelled for patient in
// one of the patient's configured namespaces (see deployment).
func configMap(ctx context.Context, cs kubernetes.Interface, ps patients.Set, patient string, params map[string]any) (*corev1.ConfigMap, error) {
	name, _ := params["configmap"].(string)
	if name == "" {
		return nil, errors.New("params.configmap is required")
	}
	ns, err := namespace(ps, patient, params)
	if err != nil {
		return nil, err
	}
	// One Get by name: a list of every ConfigMap labelled for the patient,
	// with all their data, could be as large as whoever makes them wants.
	c, err := cs.CoreV1().ConfigMaps(ns).Get(ctx, name, metav1.GetOptions{})
	if err != nil || c.Labels[PatientLabel] != patient || c.Namespace != ns {
		return nil, fmt.Errorf("no configmap %s/%s labelled %s=%s", ns, name, PatientLabel, patient)
	}
	return c, nil
}

func mustJSON(v any) json.RawMessage {
	b, _ := json.Marshal(v)
	return b
}

func mustJSONIndent(v any) []byte {
	b, _ := json.MarshalIndent(v, "", "  ")
	return b
}
