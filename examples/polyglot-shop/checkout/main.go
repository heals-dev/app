// checkout: the polyglot shop's Go service, on the heals Go SDK.
//
// It takes orders and charges them through a payment gateway. Background
// traffic places one order every 500 ms; a failed charge is reported to the
// healer as a crash signal (source "payments-gateway").
//
// Remedy: open_circuit (level 2, reversible) sends charges to the fallback
// queue instead of the gateway; its undo closes the circuit again.
//
// Fault switches:
//
//	POST /fault/gateway   the payment gateway goes down: every charge fails
//	POST /fault/clear     gateway back up, circuit closed
//	FAULT=crash           a bad deploy: panics 3 s after start (a crash loop
//	                      on Kubernetes, healed by heal-k8s rollback_rollout)
//
// Also GET /healthz, GET /status, POST /checkout. The probe needs
// HEALS_HEALER; with HEALS_TLS_CERT, HEALS_TLS_KEY and HEALS_TLS_CA it uses
// mutual TLS (required for any healer that isn't on loopback), and
// HEALS_HEALER_KEY pins the healer's signing key (without it nothing runs).
package main

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"sync/atomic"
	"time"

	heals "github.com/heals-dev/sdk-go"
)

var (
	gatewayDown atomic.Bool // the fault
	circuitOpen atomic.Bool // the remedy
	paid        atomic.Int64
	queued      atomic.Int64 // charges sent to the fallback queue
	failed      atomic.Int64
)

var errGateway = errors.New("payment gateway: connection refused")

func main() {
	release := os.Getenv("RELEASE")
	log.Printf("checkout %s starting, fault=%q", release, os.Getenv("FAULT"))
	if os.Getenv("FAULT") == "crash" {
		go func() {
			time.Sleep(3 * time.Second)
			panic("checkout " + release + ": nil map in the new pricing code (bad deploy)")
		}()
	}

	probe := startProbe()
	go traffic(probe)

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok\n")) })
	mux.HandleFunc("POST /checkout", func(w http.ResponseWriter, _ *http.Request) {
		if err := charge(); err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		w.Write([]byte("{\"status\":\"paid\"}\n"))
	})
	mux.HandleFunc("POST /fault/gateway", func(w http.ResponseWriter, _ *http.Request) {
		gatewayDown.Store(true)
		log.Print("fault: payment gateway down")
		writeStatus(w, probe)
	})
	mux.HandleFunc("POST /fault/clear", func(w http.ResponseWriter, _ *http.Request) {
		gatewayDown.Store(false)
		circuitOpen.Store(false)
		log.Print("fault: cleared")
		writeStatus(w, probe)
	})
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, _ *http.Request) { writeStatus(w, probe) })

	srv := &http.Server{Addr: ":8080", Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	log.Fatal(srv.ListenAndServe())
}

// charge pays through the gateway, or queues the payment when the circuit is open.
func charge() error {
	if circuitOpen.Load() {
		queued.Add(1)
		return nil
	}
	if gatewayDown.Load() {
		failed.Add(1)
		return errGateway
	}
	paid.Add(1)
	return nil
}

func traffic(probe *heals.Probe) {
	for range time.Tick(500 * time.Millisecond) {
		if err := charge(); err != nil && probe != nil {
			_ = probe.Crash("payments-gateway", "checkout", err)
		}
	}
}

func writeStatus(w http.ResponseWriter, probe *heals.Probe) {
	link := heals.Status{State: "off"}
	if probe != nil {
		link = probe.Status()
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{
		"service": "checkout", "release": os.Getenv("RELEASE"),
		"gateway_down": gatewayDown.Load(), "circuit_open": circuitOpen.Load(),
		"paid": paid.Load(), "queued": queued.Load(), "failed": failed.Load(),
		"heals_link": link.State, "tls": probe != nil && os.Getenv("HEALS_TLS_CERT") != "",
	})
}

func startProbe() *heals.Probe {
	addr := os.Getenv("HEALS_HEALER")
	if addr == "" {
		return nil
	}
	cfg := heals.Config{Patient: "checkout", Healer: addr}
	if cert := os.Getenv("HEALS_TLS_CERT"); cert != "" {
		tlsCfg, err := heals.ClientTLS(cert, os.Getenv("HEALS_TLS_KEY"), os.Getenv("HEALS_TLS_CA"))
		if err != nil {
			log.Fatalf("heals TLS: %v", err)
		}
		cfg.TLS = tlsCfg
	}
	if k := os.Getenv("HEALS_HEALER_KEY"); k != "" {
		cfg.HealerKeys = []string{k}
	}
	probe, err := heals.New(cfg)
	if err != nil {
		log.Fatalf("heals: %v", err)
	}
	err = probe.Remedy(heals.Remedy{
		Name:          "open_circuit",
		Level:         2,
		Reversibility: heals.Reversible,
		Description:   "Send charges to the fallback queue instead of the payment gateway.",
		Apply: func(context.Context, map[string]any) (any, error) {
			was := circuitOpen.Swap(true)
			log.Printf("heals: circuit opened (was open: %v)", was)
			return was, nil
		},
		Rollback: func(_ context.Context, undo any) error {
			circuitOpen.Store(undo.(bool))
			log.Printf("heals: circuit restored to open=%v", undo)
			return nil
		},
	})
	if err != nil {
		log.Fatalf("heals: %v", err)
	}
	probe.Start(context.Background())
	return probe
}
