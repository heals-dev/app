// heal-k8s watches Kubernetes workloads labelled heals.dev/patient=<name> and
// streams their symptoms to the heals healer.
//
//	heal-k8s --healer 127.0.0.1:7443 --kubeconfig ~/.kube/heals-kind
package main

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"log/slog"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/heals-dev/app/probes/heal_k8s/internal/detect"
	"github.com/heals-dev/app/probes/heal_k8s/internal/link"
	"github.com/heals-dev/app/probes/heal_k8s/internal/watch"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
)

var version = "dev"

func main() {
	healer := flag.String("healer", "127.0.0.1:7443", "healer address (host:port)")
	kubeconfig := flag.String("kubeconfig", "", "kubeconfig file; empty means in-cluster, then $KUBECONFIG")
	namespace := flag.String("namespace", "", "namespace to watch; empty means all")
	verbose := flag.Bool("v", false, "debug logging")
	tlsCert := flag.String("tls-cert", "", "client certificate for mutual TLS (spiffe://heals.dev/probe/<id>)")
	tlsKey := flag.String("tls-key", "", "client certificate key")
	tlsCA := flag.String("tls-ca", "", "CA certificate that signed the healer's certificate")
	tlsServerName := flag.String("tls-server-name", "", "name in the healer's certificate, when --healer is an IP address")
	flag.Parse()

	level := slog.LevelInfo
	if *verbose {
		level = slog.LevelDebug
	}
	log := slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: level}))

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

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	tlsCfg, err := clientTLS(*tlsCert, *tlsKey, *tlsCA, *tlsServerName)
	if err != nil {
		log.Error("tls", "err", err)
		os.Exit(1)
	}

	links := link.NewManager(ctx, link.Config{Addr: *healer, ProbeVersion: version, Log: log, TLS: tlsCfg})
	go report(ctx, links, log)

	log.Info("heal-k8s watching", "label", detect.PatientLabel, "namespace", *namespace, "healer", *healer)
	if err := watch.Run(ctx, cs, *namespace, func(s detect.Symptom) {
		log.Info("symptom", "patient", s.Patient, "source", s.Source, "subject", s.Subject, "kind", s.Kind, "reason", s.Reason)
		links.Emit(s)
	}); err != nil {
		log.Error("watch", "err", err)
		os.Exit(1)
	}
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

func report(ctx context.Context, links *link.Manager, log *slog.Logger) {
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
		}
	}
}
