package remedy

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sort"
	"sync"
	"time"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"

	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
)

// The known-good copy of a patient ConfigMap is kept on the ConfigMap
// itself: when it was marked, the digest of its contents, and the contents
// (data and binaryData as JSON, gzipped, base64). KnownGoodConfigs writes
// them; revert_configmap reads them.
const (
	ConfigKnownGoodAnnotation       = "heals.dev/known-good"
	ConfigKnownGoodDigestAnnotation = "heals.dev/known-good-digest"
	ConfigKnownGoodDataAnnotation   = "heals.dev/known-good-data"
)

// MaxKnownGoodConfig bounds the encoded copy: annotations share 256 KiB per
// object, so a larger ConfigMap gets no known-good copy (and can't be
// reverted).
const MaxKnownGoodConfig = 192 * 1024

// configContents is what a ConfigMap holds that a revert puts back.
type configContents struct {
	Data       map[string]string `json:"data,omitempty"`
	BinaryData map[string][]byte `json:"binaryData,omitempty"`
}

func contentsOf(cm *corev1.ConfigMap) configContents {
	return configContents{Data: cm.Data, BinaryData: cm.BinaryData}
}

// digest is a stable digest of the contents (Go sorts map keys in JSON).
func (c configContents) digest() string {
	b, _ := json.Marshal(c)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func (c configContents) encode() (string, error) {
	raw, err := json.Marshal(c)
	if err != nil {
		return "", err
	}
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	if _, err := zw.Write(raw); err != nil {
		return "", err
	}
	if err := zw.Close(); err != nil {
		return "", err
	}
	out := base64.StdEncoding.EncodeToString(buf.Bytes())
	if len(out) > MaxKnownGoodConfig {
		return "", fmt.Errorf("known-good copy would be %d bytes, over %d", len(out), MaxKnownGoodConfig)
	}
	return out, nil
}

// knownGoodContents reads the ConfigMap's known-good copy and checks it
// against its digest. The copy is bounded before and after decompression.
func knownGoodContents(cm *corev1.ConfigMap) (configContents, string, error) {
	enc, want := cm.Annotations[ConfigKnownGoodDataAnnotation], cm.Annotations[ConfigKnownGoodDigestAnnotation]
	if enc == "" || want == "" {
		return configContents{}, "", fmt.Errorf("configmap %s/%s has no known-good version yet (heal-k8s keeps one once the patient ran Ready for %s with it)", cm.Namespace, cm.Name, DefaultStableFor)
	}
	if len(enc) > MaxKnownGoodConfig {
		return configContents{}, "", errors.New("known-good copy too large")
	}
	gz, err := base64.StdEncoding.DecodeString(enc)
	if err != nil {
		return configContents{}, "", errors.New("known-good copy is not base64")
	}
	zr, err := gzip.NewReader(bytes.NewReader(gz))
	if err != nil {
		return configContents{}, "", errors.New("known-good copy is not gzip")
	}
	// A ConfigMap holds at most 1 MiB.
	raw, err := io.ReadAll(io.LimitReader(zr, 1<<20+1))
	if err != nil || len(raw) > 1<<20 {
		return configContents{}, "", errors.New("known-good copy is unreadable or too large")
	}
	var c configContents
	if err := json.Unmarshal(raw, &c); err != nil {
		return configContents{}, "", errors.New("known-good copy is not valid JSON")
	}
	if c.digest() != want {
		return configContents{}, "", errors.New("known-good copy doesn't match its digest; not used")
	}
	return c, want, nil
}

// RevertConfigMap puts a patient ConfigMap back to its known-good version:
// the contents it held while the patient's deployments ran Ready for
// DefaultStableFor (KnownGoodConfigs). It refuses a ConfigMap that is
// already at its known-good version, as rollback_rollout refuses a revision
// known to work: the failure has another cause. Reversible: the undo puts
// back what the revert replaced, unless the ConfigMap changed since.
//
// Pods read a ConfigMap as environment variables only when they start, and
// as a mounted volume after the kubelet's next sync; the applied result says
// so, and a restart_rollout step after it makes them read it now.
//
// Params: configmap, namespace (optional).
type RevertConfigMap struct {
	cs kubernetes.Interface
	ps patients.Set
}

func (r *RevertConfigMap) Describe() *healsv1.RemedyDescriptor {
	return &healsv1.RemedyDescriptor{
		Name: "revert_configmap", Domain: healsv1.Domain_DOMAIN_APP, Level: 2,
		Reversibility: healsv1.Reversibility_REVERSIBILITY_REVERSIBLE,
		BlastRadius:   healsv1.BlastRadius_BLAST_RADIUS_APPLICATION,
		Description:   "Put a patient ConfigMap back to the version it had while the patient ran healthy.",
	}
}

// AppliedNote says what a revert doesn't do by itself.
func (r *RevertConfigMap) AppliedNote() string {
	return "pods read it as env only at start, and as a volume after the kubelet's sync; restart the rollout to apply it now"
}

func (r *RevertConfigMap) Validate(ctx context.Context, patient string, params map[string]any) (Target, error) {
	cm, err := configMap(ctx, r.cs, r.ps, patient, params)
	if err != nil {
		return Target{}, err
	}
	good, digest, err := knownGoodContents(cm)
	if err != nil {
		return Target{}, err
	}
	if contentsOf(cm).digest() == digest {
		return Target{}, fmt.Errorf("configmap %s/%s is at its known-good version (since %s); the failure has another cause, not reverted",
			cm.Namespace, cm.Name, cm.Annotations[ConfigKnownGoodAnnotation])
	}
	return targetOf(cm, patient, map[string]any{"good": good, "digest": digest}), nil
}

// configUndo holds what the revert replaced, and the digest of what it
// wrote: the undo runs only while the ConfigMap still holds that.
type configUndo struct {
	t       Target
	before  configContents
	written string
}

func (r *RevertConfigMap) Apply(ctx context.Context, t Target) (Undo, error) {
	good, ok := t.Params["good"].(configContents)
	digest, _ := t.Params["digest"].(string)
	if !ok || digest == "" {
		return nil, errors.New("not a revert_configmap target")
	}
	cm, err := r.cs.CoreV1().ConfigMaps(t.Namespace).Get(ctx, t.Name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	if err := same("configmap", cm, t); err != nil {
		return nil, err
	}
	// The known-good version Validate read must still be the one marked.
	if cm.Annotations[ConfigKnownGoodDigestAnnotation] != digest {
		return nil, errors.New("the known-good version changed since the step was planned; not reverted")
	}
	before := contentsOf(cm)
	cm.Data, cm.BinaryData = good.Data, good.BinaryData
	// Update carries the resourceVersion read above: a change made in
	// between fails it rather than being overwritten.
	if _, err := r.cs.CoreV1().ConfigMaps(t.Namespace).Update(ctx, cm, metav1.UpdateOptions{}); err != nil {
		return nil, err
	}
	return configUndo{t: t, before: before, written: digest}, nil
}

func (r *RevertConfigMap) Rollback(ctx context.Context, u Undo) error {
	undo, ok := u.(configUndo)
	if !ok {
		return errors.New("not a revert_configmap undo")
	}
	cm, err := r.cs.CoreV1().ConfigMaps(undo.t.Namespace).Get(ctx, undo.t.Name, metav1.GetOptions{})
	if err != nil {
		return err
	}
	if err := same("configmap", cm, undo.t); err != nil {
		return err
	}
	if contentsOf(cm).digest() != undo.written {
		return fmt.Errorf("configmap %s/%s changed since it was reverted; not undone", cm.Namespace, cm.Name)
	}
	cm.Data, cm.BinaryData = undo.before.Data, undo.before.BinaryData
	_, err = r.cs.CoreV1().ConfigMaps(cm.Namespace).Update(ctx, cm, metav1.UpdateOptions{})
	return err
}

// KnownGoodConfigs keeps a known-good copy on each patient ConfigMap: once
// its contents have stayed the same for StableFor while every deployment of
// its patient in that namespace ran stable (all replicas updated and Ready
// for StableFor, as for revisions), the contents are written to its
// annotations. It needs patch on ConfigMaps in the patients' namespaces.
//
// Known good means the patient ran healthy with these contents in place. A
// change that pods read only at start (environment variables) can't have
// been tried until they restart, so it may be marked without having run.
type KnownGoodConfigs struct {
	CS         kubernetes.Interface
	Namespaces []string
	StableFor  time.Duration

	mu sync.Mutex
	// When each ConfigMap's current contents were first seen, by UID.
	seen map[types.UID]seenContents
}

type seenContents struct {
	digest string
	since  time.Time
}

// Mark looks at each patient ConfigMap once and writes the copies that are
// due; it returns how many, and whether patch was forbidden.
func (k *KnownGoodConfigs) Mark(ctx context.Context, now time.Time) (int, bool, []error) {
	stable := k.StableFor
	if stable <= 0 {
		stable = DefaultStableFor
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.seen == nil {
		k.seen = map[types.UID]seenContents{}
	}
	marked, live := 0, map[types.UID]bool{}
	var errs []error
	for _, ns := range k.Namespaces {
		cms, err := k.CS.CoreV1().ConfigMaps(ns).List(ctx, metav1.ListOptions{LabelSelector: PatientLabel, Limit: maxReplicaSets})
		if err != nil {
			errs = append(errs, fmt.Errorf("listing configmaps in %s: %w", ns, err))
			continue
		}
		healthy := map[string]bool{}
		for i := range cms.Items {
			cm := &cms.Items[i]
			live[cm.UID] = true
			c := contentsOf(cm)
			d := c.digest()
			s, ok := k.seen[cm.UID]
			if !ok || s.digest != d {
				k.seen[cm.UID] = seenContents{digest: d, since: now}
				continue
			}
			if cm.Annotations[ConfigKnownGoodDigestAnnotation] == d || now.Sub(s.since) < stable {
				continue
			}
			patient := cm.Labels[PatientLabel]
			ok, checked := healthy[patient]
			if !checked {
				ok, err = k.patientStable(ctx, ns, patient, now, stable)
				if err != nil {
					errs = append(errs, err)
					continue
				}
				healthy[patient] = ok
			}
			if !ok {
				continue
			}
			enc, err := c.encode()
			if err != nil {
				errs = append(errs, fmt.Errorf("configmap %s/%s: %w", ns, cm.Name, err))
				continue
			}
			patch, _ := json.Marshal(map[string]any{"metadata": map[string]any{
				// The UID and resourceVersion read: a ConfigMap changed or
				// made again since is not marked with these contents.
				"uid": cm.UID, "resourceVersion": cm.ResourceVersion,
				"annotations": map[string]string{
					ConfigKnownGoodAnnotation:       now.UTC().Format(time.RFC3339),
					ConfigKnownGoodDigestAnnotation: d,
					ConfigKnownGoodDataAnnotation:   enc,
				}}})
			if _, err := k.CS.CoreV1().ConfigMaps(ns).Patch(ctx, cm.Name, types.MergePatchType, patch, metav1.PatchOptions{}); err != nil {
				if apierrors.IsForbidden(err) {
					return marked, true, errs
				}
				errs = append(errs, fmt.Errorf("marking configmap %s/%s known good: %w", ns, cm.Name, err))
				continue
			}
			marked++
		}
	}
	for uid := range k.seen {
		if !live[uid] {
			delete(k.seen, uid)
		}
	}
	return marked, false, errs
}

// patientStable: every deployment of the patient in ns has a stable
// current revision, and there is at least one.
func (k *KnownGoodConfigs) patientStable(ctx context.Context, ns, patient string, now time.Time, stable time.Duration) (bool, error) {
	deps, err := k.CS.AppsV1().Deployments(ns).List(ctx, metav1.ListOptions{LabelSelector: PatientLabel + "=" + patient, Limit: maxReplicaSets})
	if err != nil {
		return false, fmt.Errorf("listing deployments of %s in %s: %w", patient, ns, err)
	}
	if len(deps.Items) == 0 {
		return false, nil
	}
	sort.Slice(deps.Items, func(i, j int) bool { return deps.Items[i].Name < deps.Items[j].Name })
	for i := range deps.Items {
		_, ok, err := stableRevision(ctx, k.CS, &deps.Items[i], now, stable)
		if err != nil || !ok {
			return false, err
		}
	}
	return true, nil
}
