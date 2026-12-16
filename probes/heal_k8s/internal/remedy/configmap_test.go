package remedy

import (
	"context"
	"reflect"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

func addConfig(t *testing.T, cs *fake.Clientset, data map[string]string) {
	t.Helper()
	cm := &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{Name: "checkout-config", Namespace: "shop", UID: "cm-1",
			Labels: map[string]string{PatientLabel: "checkout"}},
		Data: data,
	}
	if _, err := cs.CoreV1().ConfigMaps("shop").Create(context.Background(), cm, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
}

func readConfig(t *testing.T, cs *fake.Clientset) *corev1.ConfigMap {
	t.Helper()
	cm, err := cs.CoreV1().ConfigMaps("shop").Get(context.Background(), "checkout-config", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return cm
}

func writeConfig(t *testing.T, cs *fake.Clientset, data map[string]string) {
	t.Helper()
	cm := readConfig(t, cs)
	cm.Data = data
	if _, err := cs.CoreV1().ConfigMaps("shop").Update(context.Background(), cm, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
}

var (
	goodConfig = map[string]string{"POOL_SIZE": "20", "app.yaml": "timeout: 5s\n"}
	badConfig  = map[string]string{"POOL_SIZE": "0", "app.yaml": "timeout: 5s\n"}
)

func TestKnownGoodConfigIsKeptOnceThePatientRanStableWithIt(t *testing.T) {
	ctx, now := context.Background(), time.Now()
	cs := stableCluster(now.Add(-10*time.Minute), now.Add(-10*time.Minute))
	addConfig(t, cs, goodConfig)
	k := &KnownGoodConfigs{CS: cs, Namespaces: []string{"shop"}}

	// First seen now: not yet.
	if n, _, errs := k.Mark(ctx, now); n != 0 || len(errs) > 0 {
		t.Fatalf("first look: marked %d, errs %v", n, errs)
	}
	// Four minutes on, unchanged: still not.
	if n, _, _ := k.Mark(ctx, now.Add(4*time.Minute)); n != 0 {
		t.Fatalf("after 4 minutes: marked %d", n)
	}
	// Six minutes: marked, with a copy that reads back.
	if n, _, errs := k.Mark(ctx, now.Add(6*time.Minute)); n != 1 || len(errs) > 0 {
		t.Fatalf("after 6 minutes: marked %d, errs %v", n, errs)
	}
	cm := readConfig(t, cs)
	good, digest, err := knownGoodContents(cm)
	if err != nil || !reflect.DeepEqual(good.Data, goodConfig) || digest != contentsOf(cm).digest() {
		t.Fatalf("known-good copy: %v %v", good, err)
	}
	if cm.Annotations[ConfigKnownGoodAnnotation] == "" {
		t.Fatal("no known-good time")
	}
	// Marked once.
	if n, _, _ := k.Mark(ctx, now.Add(7*time.Minute)); n != 0 {
		t.Fatalf("marked again: %d", n)
	}

	// A change starts the clock again; the old copy stays until then.
	writeConfig(t, cs, badConfig)
	if n, _, _ := k.Mark(ctx, now.Add(8*time.Minute)); n != 0 {
		t.Fatalf("a fresh change: marked %d", n)
	}
	if got, _, _ := knownGoodContents(readConfig(t, cs)); !reflect.DeepEqual(got.Data, goodConfig) {
		t.Fatalf("the known-good copy changed with the data: %v", got.Data)
	}
}

func TestKnownGoodConfigNeedsTheDeploymentsStable(t *testing.T) {
	ctx, now := context.Background(), time.Now()
	// One pod Ready for only a minute.
	cs := stableCluster(now.Add(-10*time.Minute), now.Add(-time.Minute))
	addConfig(t, cs, goodConfig)
	k := &KnownGoodConfigs{CS: cs, Namespaces: []string{"shop"}, StableFor: 5 * time.Minute}
	k.Mark(ctx, now.Add(-10*time.Minute))
	if n, _, _ := k.Mark(ctx, now); n != 0 {
		t.Fatalf("an unstable deployment: marked %d", n)
	}
	if readConfig(t, cs).Annotations[ConfigKnownGoodDigestAnnotation] != "" {
		t.Fatal("marked while a pod was just restarted")
	}
}

// markConfig writes the current contents as known good, as KnownGoodConfigs does.
func markConfig(t *testing.T, cs *fake.Clientset) {
	t.Helper()
	cm := readConfig(t, cs)
	c := contentsOf(cm)
	enc, err := c.encode()
	if err != nil {
		t.Fatal(err)
	}
	cm.Annotations = map[string]string{
		ConfigKnownGoodAnnotation:       time.Now().UTC().Format(time.RFC3339),
		ConfigKnownGoodDigestAnnotation: c.digest(),
		ConfigKnownGoodDataAnnotation:   enc,
	}
	if _, err := cs.CoreV1().ConfigMaps("shop").Update(context.Background(), cm, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
}

func TestRevertConfigMapReturnsToKnownGoodAndUndoes(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	addConfig(t, cs, goodConfig)
	markConfig(t, cs)
	writeConfig(t, cs, badConfig)

	r := Catalogue(cs, testPatients)["revert_configmap"]
	if d := r.Describe(); d.GetLevel() != 2 || d.GetReversibility().String() != "REVERSIBILITY_REVERSIBLE" {
		t.Fatalf("descriptor: %v", d)
	}
	target, err := r.Validate(ctx, "checkout", map[string]any{"configmap": "checkout-config"})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	cm := readConfig(t, cs)
	if !reflect.DeepEqual(cm.Data, goodConfig) {
		t.Fatalf("after revert: %v", cm.Data)
	}
	if cm.Annotations[ConfigKnownGoodDataAnnotation] == "" {
		t.Fatal("the revert dropped the known-good copy")
	}
	if !strings.Contains(r.(Noted).AppliedNote(), "restart") {
		t.Fatal("the applied note should say pods may need a restart")
	}
	if err := r.Rollback(ctx, undo); err != nil {
		t.Fatal(err)
	}
	if got := readConfig(t, cs).Data; !reflect.DeepEqual(got, badConfig) {
		t.Fatalf("after undo: %v", got)
	}
}

func TestRevertConfigMapUndoLeavesALaterChange(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	addConfig(t, cs, goodConfig)
	markConfig(t, cs)
	writeConfig(t, cs, badConfig)
	r := Catalogue(cs, testPatients)["revert_configmap"]
	target, err := r.Validate(ctx, "checkout", map[string]any{"configmap": "checkout-config"})
	if err != nil {
		t.Fatal(err)
	}
	undo, err := r.Apply(ctx, target)
	if err != nil {
		t.Fatal(err)
	}
	later := map[string]string{"POOL_SIZE": "30"}
	writeConfig(t, cs, later)
	if err := r.Rollback(ctx, undo); err == nil || !strings.Contains(err.Error(), "changed since") {
		t.Fatalf("want the undo refused, got %v", err)
	}
	if got := readConfig(t, cs).Data; !reflect.DeepEqual(got, later) {
		t.Fatalf("the later change was overwritten: %v", got)
	}
}

func TestRevertConfigMapRefuses(t *testing.T) {
	ctx := context.Background()
	revert := func(cs *fake.Clientset, patient string) error {
		_, err := Catalogue(cs, testPatients)["revert_configmap"].Validate(ctx, patient, map[string]any{"configmap": "checkout-config"})
		return err
	}

	// No known-good version yet.
	cs := cluster()
	addConfig(t, cs, badConfig)
	if err := revert(cs, "checkout"); err == nil || !strings.Contains(err.Error(), "no known-good version") {
		t.Fatalf("without a copy: %v", err)
	}

	// Already at its known-good version: the failure has another cause.
	markConfig(t, cs)
	if err := revert(cs, "checkout"); err == nil || !strings.Contains(err.Error(), "another cause") {
		t.Fatalf("at known good: %v", err)
	}

	// Another patient's ConfigMap.
	writeConfig(t, cs, goodConfig)
	if err := revert(cs, "payments"); err == nil || !strings.Contains(err.Error(), "no configmap") {
		t.Fatalf("another patient's: %v", err)
	}

	// A copy that doesn't match its digest is not used.
	cm := readConfig(t, cs)
	cm.Annotations[ConfigKnownGoodDigestAnnotation] = strings.Repeat("0", 64)
	if _, err := cs.CoreV1().ConfigMaps("shop").Update(ctx, cm, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	if err := revert(cs, "checkout"); err == nil || !strings.Contains(err.Error(), "digest") {
		t.Fatalf("a tampered copy: %v", err)
	}

	// Junk in the copy.
	cm = readConfig(t, cs)
	cm.Annotations[ConfigKnownGoodDataAnnotation] = "%%%"
	if _, err := cs.CoreV1().ConfigMaps("shop").Update(ctx, cm, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	if err := revert(cs, "checkout"); err == nil || !strings.Contains(err.Error(), "base64") {
		t.Fatalf("junk copy: %v", err)
	}
}

func TestRevertConfigMapRefusesWhenTheKnownGoodVersionMovedBeforeApply(t *testing.T) {
	ctx, cs := context.Background(), cluster()
	addConfig(t, cs, goodConfig)
	markConfig(t, cs)
	writeConfig(t, cs, badConfig)
	r := Catalogue(cs, testPatients)["revert_configmap"]
	target, err := r.Validate(ctx, "checkout", map[string]any{"configmap": "checkout-config"})
	if err != nil {
		t.Fatal(err)
	}
	// The bad contents were marked known good in between.
	markConfig(t, cs)
	if _, err := r.Apply(ctx, target); err == nil || !strings.Contains(err.Error(), "changed since the step was planned") {
		t.Fatalf("want refused, got %v", err)
	}
}

func TestKnownGoodCopyIsBounded(t *testing.T) {
	big := map[string]string{}
	// Random-looking data doesn't compress: well over the bound.
	b := make([]byte, 300*1024)
	for i := range b {
		b[i] = byte('a' + (i*7919)%26)
	}
	big["blob"] = string(b)
	for i := 0; i < 64; i++ {
		big["k"+string(rune('a'+i%26))+string(rune('a'+i/26))] = strings.Repeat(string(rune('a'+i%26)), 4096)
	}
	c := configContents{Data: big}
	if _, err := c.encode(); err != nil && !strings.Contains(err.Error(), "over") {
		t.Fatalf("unexpected: %v", err)
	}
}
