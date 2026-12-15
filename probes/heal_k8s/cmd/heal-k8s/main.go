// heal-k8s watches Kubernetes workloads labelled heals.dev/patient=<name> and
// streams their symptoms to the heals healer. --patients says which namespaces
// each patient lives in: the label counts, and a remedy acts, only there.
//
//	heal-k8s --healer 127.0.0.1:7443 --kubeconfig ~/.kube/heals-kind --patients "checkout=shop"
package main

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"log/slog"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	"github.com/heals-dev/app/probes/heal_k8s/internal/link"
	"github.com/heals-dev/app/probes/heal_k8s/internal/patients"
	"github.com/heals-dev/app/probes/heal_k8s/internal/remedy"
	"github.com/heals-dev/app/probes/heal_k8s/internal/treat"
	"github.com/heals-dev/app/probes/heal_k8s/internal/watch"
	"github.com/heals-dev/app/protocol/admission"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
)

var version = "dev"

func main() {
	healer := flag.String("healer", "127.0.0.1:7443", "healer address (host:port)")
	kubeconfig := flag.String("kubeconfig", "", "kubeconfig file; empty means in-cluster, then $KUBECONFIG")
	namespace := flag.String("namespace", "", "watch only this one of --patients' namespaces; empty means all of them")
	verbose := flag.Bool("v", false, "debug logging")
	tlsCert := flag.String("tls-cert", "", "client certificate for mutual TLS (spiffe://heals.dev/probe/<id>)")
	tlsKey := flag.String("tls-key", "", "client certificate key")
	tlsCA := flag.String("tls-ca", "", "CA certificate that signed the healer's certificate")
	tlsServerName := flag.String("tls-server-name", "", "name in the healer's certificate, when --healer is an IP address")
	healerID := flag.String("healer-id", link.HealerID, "identity the healer's certificate must carry, as a URI SAN")
	healerKeys := flag.String("healer-key", "", "comma-separated public key files of the healer to pin; without them no treatment runs")
	killSwitch := flag.Bool("kill-switch", false, "refuse every treatment (signals still flow)")
	netpolEnforced := flag.Bool("networkpolicy-enforced", false,
		"the cluster's network plugin enforces NetworkPolicy; without it isolate_workload refuses to run")
	netpolEndsEstablished := flag.Bool("networkpolicy-ends-established", false,
		"the network plugin also ends connections established before a new NetworkPolicy; without it an applied isolation says they may survive")
	netpolCheck := flag.String("networkpolicy-check", "",
		"confirm that the network plugin enforces an isolation before reporting it applied: cilium (reads the pods' CiliumEndpoints); without it applied means the policy is made")
	netpolCheckTimeout := flag.Duration("networkpolicy-check-timeout", remedy.DefaultEnforcementTimeout,
		"how long an isolation waits for --networkpolicy-check; one not enforced by then is undone and fails")
	keepEgress := flag.String("isolation-keep-egress", "",
		"egress every isolation keeps, comma-separated cidr:port[/protocol] (e.g. the healer's address for the patient's own probe)")
	evidenceLogs := flag.Bool("evidence-logs", false,
		"capture_evidence also captures the last lines of container logs, redacted (best-effort); they can hold secrets")
	maxPods := flag.Int("max-pods", watch.DefaultPodsPerShare,
		"pods cached per patient and namespace (and per namespace for unconfigured patients); more are not watched")
	maxDeployments := flag.Int("max-deployments", watch.DefaultDeploymentsPerShare,
		"deployments cached per patient and namespace (and per namespace for unconfigured patients); more are not watched")
	offerSmoke := flag.Bool("offer-smoke", false,
		"offer smoke_noop, the remedy that does nothing, so heals doctor --smoke can heal these patients end to end")
	patientSpec := flag.String("patients", os.Getenv("HEALS_PATIENTS"),
		"patients and their namespaces, 'patient=ns[,ns...];...' (default $HEALS_PATIENTS); required")
	flag.Parse()

	level := slog.LevelInfo
	if *verbose {
		level = slog.LevelDebug
	}
	log := slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: level}))

	ps, err := patients.Parse(*patientSpec)
	if err != nil {
		log.Error("--patients", "err", err)
		os.Exit(2)
	}
	// Only the patients' namespaces are watched: nothing elsewhere is listed
	// or cached, whoever can create objects there.
	watched := ps.Watched(*namespace)
	if len(watched) == 0 {
		log.Error("--namespace is none of --patients' namespaces", "namespace", *namespace)
		os.Exit(2)
	}
	if *maxPods < 1 || *maxDeployments < 1 {
		log.Error("--max-pods and --max-deployments must be at least 1", "max_pods", *maxPods, "max_deployments", *maxDeployments)
		os.Exit(2)
	}
	keep, err := remedy.ParseKeepEgress(*keepEgress)
	if err != nil {
		log.Error("--isolation-keep-egress", "err", err)
		os.Exit(2)
	}

	cfg, err := restConfig(*kubeconfig)
	if err != nil {
		log.Error("kubernetes config", "err", err)
		os.Exit(1)
	}
	cs, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		log.Error("kubernetes client", "err", err)
		os.Exit(1)
	}
	// Owner lookups get a client of their own, rate limited to their budget,
	// so pods naming many owners never hold up remedies on cs's limiter.
	lookupCfg := rest.CopyConfig(cfg)
	qps, burst := watch.LookupBudget(len(ps))
	lookupCfg.QPS, lookupCfg.Burst = float32(qps), burst
	lookups, err := kubernetes.NewForConfig(lookupCfg)
	if err != nil {
		log.Error("kubernetes client", "err", err)
		os.Exit(1)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	tlsCfg, err := clientTLS(*tlsCert, *tlsKey, *tlsCA, *tlsServerName)
	if tlsCfg != nil {
		tlsCfg.VerifyConnection = link.VerifyHealer(*healerID)
	}
	if err != nil {
		log.Error("tls", "err", err)
		os.Exit(1)
	}

	keys, err := pinnedKeys(*healerKeys)
	if err != nil {
		log.Error("healer keys", "err", err)
		os.Exit(1)
	}
	var check remedy.Enforcement
	switch *netpolCheck {
	case "":
	case "cilium":
		check = remedy.CiliumEndpoints{Client: cs.CoreV1().RESTClient()}
	default:
		log.Error("--networkpolicy-check: unknown network plugin (cilium)", "value", *netpolCheck)
		os.Exit(2)
	}
	if *netpolCheckTimeout <= 0 || *netpolCheckTimeout > 2*time.Minute {
		log.Error("--networkpolicy-check-timeout must be more than 0 and at most 2m", "value", *netpolCheckTimeout)
		os.Exit(2)
	}
	catalogue := remedy.Catalogue(cs, ps, remedy.WithIsolation(remedy.Isolation{Enforced: *netpolEnforced, EndsEstablished: *netpolEndsEstablished, KeepEgress: keep, Check: check, CheckTimeout: *netpolCheckTimeout}),
		remedy.WithEvidenceLogs(*evidenceLogs), remedy.WithSmoke(*offerSmoke, log))
	exec := treat.New(treat.Config{Keys: keys, Remedies: catalogue, KillSwitch: *killSwitch, Log: log})

	links := link.NewManager(ctx, link.Config{
		Addr: *healer, ProbeVersion: version, Log: log, TLS: tlsCfg,
		Remedies: remedy.Descriptors(catalogue), Treat: exec.Handle,
	}, ps)
	// Every patient's link from the start: a patient's remedies must be
	// there when its incident came only from ingest.
	links.StartAll(watched)
	// Each patient's pods and deployments in each namespace have a share of
	// their cache, and so do each namespace's of unconfigured patients.
	podCap := watch.NewPodCap(*maxPods, watch.Shares(watched, ps), ps.Allows, log)
	depCap := watch.NewDeploymentCap(*maxDeployments, watch.Shares(watched, ps), ps.Allows, log)
	go report(ctx, links, podCap, depCap, log)
	// Revisions that ran stable are marked known good: rollback_rollout
	// returns only to one, and never rolls back from one.
	go remedy.KnownGood{CS: cs, Namespaces: watched, Log: log}.Run(ctx)

	log.Info("heal-k8s watching", "label", detect.PatientLabel, "namespaces", watched, "healer", *healer, "patients", ps)
	// links.Emit logs a symptom only once admitted, within its namespace's
	// log limit: anyone who can create pods in a watched namespace makes them.
	if err := watch.Run(ctx, cs, lookups, watched, len(ps), ps.Allows, podCap, depCap, links.Emit); err != nil {
		log.Error("watch", "err", err)
		os.Exit(1)
	}
}

// pinnedKeys reads the healer's public key files. None is allowed: the
// operator then only watches, and refuses every treatment.
func pinnedKeys(list string) (map[string]admission.Key, error) {
	if list == "" {
		return map[string]admission.Key{}, nil
	}
	return admission.ReadPinned(strings.Split(list, ",")...)
}

// clientTLS builds the mutual TLS settings from the flags: all of cert, key
// and CA, or none (plaintext, which the healer accepts only on loopback). A
// partial set is an error, never a silent fall back to plaintext.
func clientTLS(cert, key, ca, serverName string) (*tls.Config, error) {
	set := 0
	for _, f := range []string{cert, key, ca} {
		if f != "" {
			set++
		}
	}
	switch {
	case set == 0 && serverName == "":
		return nil, nil
	case set < 3:
		return nil, errors.New("mutual TLS needs --tls-cert, --tls-key and --tls-ca together")
	}
	cfg, err := link.ClientTLS(cert, key, ca)
	if err != nil {
		return nil, err
	}
	cfg.ServerName = serverName
	return cfg, nil
}

func restConfig(path string) (*rest.Config, error) {
	if path != "" {
		return clientcmd.BuildConfigFromFlags("", path)
	}
	if cfg, err := rest.InClusterConfig(); err == nil {
		return cfg, nil
	}
	rules := clientcmd.NewDefaultClientConfigLoadingRules()
	return clientcmd.NewNonInteractiveDeferredLoadingClientConfig(rules, &clientcmd.ConfigOverrides{}).ClientConfig()
}

func report(ctx context.Context, links *link.Manager, podCap, depCap *watch.Cap, log *slog.Logger) {
	t := time.NewTicker(30 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			for p, s := range links.Links() {
				log.Info("link", "patient", p, "status", s.Status, "sent", s.Sent, "buffered", s.Buffered, "pending", s.Pending, "dropped", s.Dropped)
			}
			if d := links.Dropped(); len(d) > 0 {
				log.Info("symptoms ignored", "by_reason", d)
			}
			if n := podCap.Refused.Load(); n > 0 {
				log.Info("pod events not watched (pod cache share full)", "total", n)
			}
			if n := depCap.Refused.Load(); n > 0 {
				log.Info("deployment events not watched (deployment cache share full)", "total", n)
			}
		}
	}
}
