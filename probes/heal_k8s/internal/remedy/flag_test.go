package remedy

import (
	"context"
	"encoding/json"
	"reflect"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

const flagsJSON = `{
  "$schema": "https://flagd.dev/schema/v0/flags.json",
  "flags": {
    "new-checkout": {
      "state": "ENABLED",
      "variants": {"on": true, "off": false},
      "defaultVariant": "on",
      "targeting": {"if": [{"in": ["@beta.example", {"var": "email"}]}, "on", "off"]}
    },
    "banner": {"state": "ENABLED", "variants": {"a": "Sale", "b": "Welcome"}, "defaultVariant": "a"}
  }
}`

func flagCluster() *fake.Clientset {
	cm := func(name, patient, data string) *corev1.ConfigMap {
		return &corev1.ConfigMap{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "shop", Labels: map[string]string{PatientLabel: patient}},
			Data:       map[string]string{DefaultFlagKey: data},
		}
	}
	return fake.NewClientset(cm("flags", "checkout", flagsJSON), cm("payments-flags", "payments", flagsJSON), cm("broken", "checkout", "{not json"))
}

func flagDoc(t *testing.T, cs *fake.Clientset, name string) map[string]any {
	t.Helper()
	c, err := cs.CoreV1().ConfigMaps("shop").Get(context.Background(), name, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := json.Unmarshal([]byte(c.Data[DefaultFlagKey]), &doc); err != nil {
		t.Fatal(err)
	}
	return doc
}

func flagOf(doc map[string]any, name string) map[string]any {
	return doc["flags"].(map[string]any)[name].(map[string]any)
}

func TestSetFlagFlipsAndUndoes(t *testing.T) {
	ctx, cs := context.Background(), flagCluster()
	r := Catalogue(cs, testPatients)["set_flag"]
	before := flagDoc(t, cs, "flags")

	target, err := r.Validate(ctx, "checkout", map[string]any{"configmap": "flags", "flag": "new-checkout", "variant": "off", "state": "DISABLED"})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	after := flagDoc(t, cs, "flags")
	f := flagOf(after, "new-checkout")
	if f["defaultVariant"] != "off" || f["state"] != "DISABLED" {
		t.Fatalf("flag after apply: %v", f)
	}
	// Everything else is kept: the other flag, targeting, the schema.
	if !reflect.DeepEqual(flagOf(after, "banner"), flagOf(before, "banner")) ||
		!reflect.DeepEqual(f["targeting"], flagOf(before, "new-checkout")["targeting"]) ||
		after["$schema"] != before["$schema"] {
		t.Fatal("apply changed more than the flag's variant and state")
	}

	if err := r.Rollback(ctx, undo); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(flagDoc(t, cs, "flags"), before) {
		t.Fatal("undo did not restore the document")
	}
}

func TestSetFlagUndoRemovesAFieldThatWasAbsent(t *testing.T) {
	ctx := context.Background()
	cs := fake.NewClientset(&corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{Name: "flags", Namespace: "shop", Labels: map[string]string{PatientLabel: "checkout"}},
		Data:       map[string]string{DefaultFlagKey: `{"flags":{"x":{"variants":{"on":true,"off":false},"defaultVariant":"on"}}}`},
	})
	r := Catalogue(cs, testPatients)["set_flag"]
	target, err := r.Validate(ctx, "checkout", map[string]any{"configmap": "flags", "flag": "x", "state": "DISABLED"})
	if err != nil {
		t.Fatal(err)
	}
	undo, _ := r.Apply(ctx, target)
	if err := r.Rollback(ctx, undo); err != nil {
		t.Fatal(err)
	}
	if _, has := flagOf(flagDoc(t, cs, "flags"), "x")["state"]; has {
		t.Fatal("state was absent before; undo should remove it")
	}
}

func TestSetFlagRefusals(t *testing.T) {
	ctx, cs := context.Background(), flagCluster()
	r := Catalogue(cs, testPatients)["set_flag"]
	bad := []map[string]any{
		{"configmap": "payments-flags", "flag": "banner", "variant": "b"}, // another patient's
		{"configmap": "flags", "flag": "nope", "variant": "on"},
		{"configmap": "flags", "flag": "banner", "variant": "z"},
		{"configmap": "flags", "flag": "banner", "state": "MAYBE"},
		{"configmap": "flags", "flag": "banner"},
		{"configmap": "flags", "variant": "a"},
		{"flag": "banner", "variant": "a"},
		{"configmap": "flags", "key": "other.json", "flag": "banner", "variant": "a"},
		{"configmap": "broken", "flag": "banner", "variant": "a"},
	}
	for _, p := range bad {
		if _, err := r.Validate(ctx, "checkout", p); err == nil {
			t.Errorf("params %v: want an error", p)
		}
	}
	c, _ := cs.CoreV1().ConfigMaps("shop").Get(ctx, "broken", metav1.GetOptions{})
	if c.Data[DefaultFlagKey] != "{not json" {
		t.Fatal("a refused change must leave the ConfigMap untouched")
	}
}
