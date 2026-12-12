package remedy

import (
	"context"
	"encoding/json"
	"errors"
	"reflect"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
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

// The ConfigMap is found with one Get by name: never a list of every
// ConfigMap labelled for the patient, with all their data.
func TestSetFlagReadsTheConfigMapByName(t *testing.T) {
	ctx, cs := context.Background(), flagCluster()
	cs.PrependReactor("list", "configmaps", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("listed")
	})
	if _, err := Catalogue(cs, testPatients)["set_flag"].Validate(ctx, "checkout", map[string]any{"configmap": "flags", "flag": "banner", "variant": "b"}); err != nil {
		t.Fatal(err)
	}
}

// Apply and Rollback refuse a ConfigMap replaced or relabelled since, and the
// undo leaves a flag field that someone changed again.
func TestSetFlagRechecksTheConfigMap(t *testing.T) {
	ctx := context.Background()
	params := map[string]any{"configmap": "flags", "flag": "banner", "variant": "b"}
	recreate := func(cs *fake.Clientset, labels map[string]string) {
		c, _ := cs.CoreV1().ConfigMaps("shop").Get(ctx, "flags", metav1.GetOptions{})
		_ = cs.CoreV1().ConfigMaps("shop").Delete(ctx, "flags", metav1.DeleteOptions{})
		c.UID, c.ResourceVersion, c.Labels = "cm-2", "", labels
		if _, err := cs.CoreV1().ConfigMaps("shop").Create(ctx, c, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	for _, labels := range []map[string]string{{PatientLabel: "checkout"}, {}} {
		cs := flagCluster()
		r := Catalogue(cs, testPatients)["set_flag"]
		target, err := r.Validate(ctx, "checkout", params)
		if err != nil {
			t.Fatal(err)
		}
		recreate(cs, labels)
		if _, err := r.Apply(ctx, target); err == nil {
			t.Errorf("apply reached a ConfigMap replaced since validation (labels %v)", labels)
		}

		cs = flagCluster()
		r = Catalogue(cs, testPatients)["set_flag"]
		target, _ = r.Validate(ctx, "checkout", params)
		undo, err := r.Apply(ctx, target)
		if err != nil {
			t.Fatal(err)
		}
		recreate(cs, labels)
		if err := r.Rollback(ctx, undo); err == nil {
			t.Errorf("the undo reached a ConfigMap replaced since (labels %v)", labels)
		}
	}

	// Someone set the variant again: the undo leaves it.
	cs := flagCluster()
	r := Catalogue(cs, testPatients)["set_flag"]
	target, _ := r.Validate(ctx, "checkout", params)
	undo, _ := r.Apply(ctx, target)
	again, _ := r.Validate(ctx, "checkout", map[string]any{"configmap": "flags", "flag": "banner", "variant": "a"})
	if _, err := r.Apply(ctx, again); err != nil {
		t.Fatal(err)
	}
	if err := r.Rollback(ctx, undo); err == nil || !strings.Contains(err.Error(), "changed since") {
		t.Fatalf("want a refusal, got %v", err)
	}
	if f := flagOf(flagDoc(t, cs, "flags"), "banner"); f["defaultVariant"] != "a" {
		t.Fatalf("the later change was undone: %v", f)
	}
}
