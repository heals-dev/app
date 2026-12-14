package remedy

import (
	"context"
	"encoding/json"
	"fmt"
	"time"

	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/rest"
)

// Enforcement tells whether the network plugin enforces, on one pod, the
// policies that select it by the given labels. A NetworkPolicy exists as
// soon as the API server stores it; the plugin enforces it later, and on a
// pod labelled for it only once the plugin has taken the label in. On
// Cilium that is when the pod's security identity carries the label, which
// can take tens of seconds; until then the pod's traffic goes on as before.
type Enforcement interface {
	// Enforced is true once the pod (that UID) is enforced with want among
	// its labels; false while it isn't yet. An error ends the wait.
	Enforced(ctx context.Context, namespace, pod string, uid types.UID, want map[string]string) (bool, error)
	// Name says which plugin, for errors.
	Name() string
}

// DefaultEnforcementTimeout is how long an isolation waits for its plugin
// when the operator doesn't say: Cilium has taken 20 to 35 s to give a pod a
// new identity on a small busy cluster.
const DefaultEnforcementTimeout = 90 * time.Second

// enforcementPoll is how often an isolation asks the plugin again.
var enforcementPoll = 500 * time.Millisecond

// CiliumEndpoints reads Cilium's CiliumEndpoint of a pod (cilium.io/v2, the
// pod's name in its namespace; heal-k8s needs get on ciliumendpoints there).
// The pod is enforced with want once its endpoint belongs to that pod, is
// ready (its policy regenerated) and its identity carries every want label.
type CiliumEndpoints struct{ Client rest.Interface }

func (CiliumEndpoints) Name() string { return "cilium" }

func (c CiliumEndpoints) Enforced(ctx context.Context, ns, pod string, uid types.UID, want map[string]string) (bool, error) {
	raw, err := c.Client.Get().AbsPath("/apis/cilium.io/v2/namespaces", ns, "ciliumendpoints", pod).DoRaw(ctx)
	if err != nil {
		return false, err
	}
	return ciliumEnforced(raw, uid, want)
}

// ciliumEnforced reads a CiliumEndpoint: false while it is another pod's
// (made before this pod, say), not ready, or without a want label.
func ciliumEnforced(raw []byte, uid types.UID, want map[string]string) (bool, error) {
	var cep struct {
		Metadata struct {
			OwnerReferences []struct {
				Kind string    `json:"kind"`
				UID  types.UID `json:"uid"`
			} `json:"ownerReferences"`
		} `json:"metadata"`
		Status struct {
			State    string `json:"state"`
			Identity struct {
				Labels []string `json:"labels"`
			} `json:"identity"`
		} `json:"status"`
	}
	if err := json.Unmarshal(raw, &cep); err != nil {
		return false, fmt.Errorf("ciliumendpoint: %w", err)
	}
	owned := false
	for _, o := range cep.Metadata.OwnerReferences {
		owned = owned || (o.Kind == "Pod" && o.UID == uid)
	}
	if !owned || cep.Status.State != "ready" {
		return false, nil
	}
	have := map[string]bool{}
	for _, l := range cep.Status.Identity.Labels {
		have[l] = true
	}
	for k, v := range want {
		if !have["k8s:"+k+"="+v] {
			return false, nil
		}
	}
	return true, nil
}

// waitEnforced asks e until the pod is enforced with want, for at most
// timeout. Errors from the plugin's API are asked again (the endpoint may
// not be there yet) and the last one is reported at the end.
func waitEnforced(ctx context.Context, e Enforcement, timeout time.Duration, ns, pod string, uid types.UID, want map[string]string) error {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	var last error
	for {
		ok, err := e.Enforced(ctx, ns, pod, uid, want)
		if ok && err == nil {
			return nil
		}
		last = err
		select {
		case <-ctx.Done():
			if last != nil {
				return fmt.Errorf("%s did not enforce the isolation on pod %s/%s within %s (last: %v)", e.Name(), ns, pod, timeout, last)
			}
			return fmt.Errorf("%s did not enforce the isolation on pod %s/%s within %s", e.Name(), ns, pod, timeout)
		case <-time.After(enforcementPoll):
		}
	}
}
