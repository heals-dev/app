// checkout: the polyglot shop's Go service, on the heals Go SDK.
//
// POST /checkout {"order_id": "...", "amount": 12} charges the order and asks
// for a confirmation e-mail. Two modes:
//
//   - flow: PAYMENTS_URL and NOTIFICATIONS_URL name the payments and
//     notifications services. The charge goes to payments (600 ms timeout,
//     two retries with backoff; payments dedups by order id) and the
//     confirmation to notifications (400 ms, one retry). A failing payments
//     fails the order; a failing notifications only leaves the confirmation
//     pending. Either is reported as a dependency symptom: a "vital" signal,
//     source "dependency_degraded", subject the dependency. No runbook treats
//     those: the dependency's own probe reports the root cause.
//   - standalone: a downstream URL that isn't set, or hasn't answered
//     /healthz yet (checked every 2 s; readiness waits up to 10 s for the
//     first answer), is simulated: charges and confirmations succeed at once.
//     With TRAFFIC unset (not "off") checkout also places its own background
//     orders, one every 500 ms.
//
// checkout's own fault is its payment gateway client: a failed charge there
// is reported as a crash (source "payments-gateway"). Remedy: open_circuit
// (level 2, reversible) sends charges to the fallback queue (settled later);
// its undo closes the circuit again.
//
// Fault switches:
//
//	POST /fault/gateway   the gateway client fails: every charge fails here
//	POST /fault/clear     gateway client back, circuit closed
//	FAULT=crash           a bad deploy: panics 3 s after start
//
// Also GET /healthz and GET /status. The probe needs HEALS_HEALER; with
// HEALS_TLS_CERT, HEALS_TLS_KEY and HEALS_TLS_CA it uses mutual TLS (required
// for any healer that isn't on loopback), and HEALS_HEALER_KEY pins the
// healer's signing key (without it nothing runs).
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strconv"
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
	confirmed   atomic.Int64
	pending     atomic.Int64 // confirmations that couldn't be handed over
	orderSeq    atomic.Int64
	probe       *heals.Probe
)

var errGateway = errors.New("payment gateway client: connection refused")

// dep is a downstream service: in flow mode once it has answered /healthz.
type dep struct {
	name    string
	url     string
	reached atomic.Bool
	checked atomic.Bool // the first check is done (or timed out)
}

func (d *dep) flow() bool { return d.url != "" && d.reached.Load() }

func (d *dep) mode() string {
	if d.flow() {
		return "flow"
	}
	return "standalone"
}

// watch checks /healthz until the dependency first answers; from then on it
// is in flow mode, and later failures are its failures, not a reason to
// simulate it.
func (d *dep) watch() {
	if d.url == "" {
		d.checked.Store(true)
		return
	}
	start := time.Now()
	c := &http.Client{Timeout: time.Second}
	for {
		if r, err := c.Get(d.url + "/healthz"); err == nil {
			r.Body.Close()
			if r.StatusCode == http.StatusOK {
				d.reached.Store(true)
				d.checked.Store(true)
				log.Printf("%s at %s: flow mode", d.name, d.url)
				return
			}
		}
		if time.Since(start) > 10*time.Second && !d.checked.Swap(true) {
			log.Printf("%s at %s not answering: standalone until it does", d.name, d.url)
		}
		time.Sleep(2 * time.Second)
	}
}

var payments = &dep{name: "payments", url: os.Getenv("PAYMENTS_URL")}
var notifications = &dep{name: "notifications", url: os.Getenv("NOTIFICATIONS_URL")}

func main() {
	release := os.Getenv("RELEASE")
	log.Printf("checkout %s starting, fault=%q", release, os.Getenv("FAULT"))
	if os.Getenv("FAULT") == "crash" {
		go func() {
			time.Sleep(3 * time.Second)
			panic("checkout " + release + ": nil map in the new pricing code (bad deploy)")
		}()
	}

	probe = startProbe()
	go payments.watch()
	go notifications.watch()
	if os.Getenv("TRAFFIC") != "off" {
		go traffic()
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		if !payments.checked.Load() || !notifications.checked.Load() {
			http.Error(w, "checking dependencies", http.StatusServiceUnavailable)
			return
		}
		w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("POST /checkout", handleCheckout)
	mux.HandleFunc("POST /fault/gateway", func(w http.ResponseWriter, _ *http.Request) {
		gatewayDown.Store(true)
		log.Print("fault: payment gateway client down")
		writeJSON(w, http.StatusOK, status())
	})
	mux.HandleFunc("POST /fault/clear", func(w http.ResponseWriter, _ *http.Request) {
		gatewayDown.Store(false)
		circuitOpen.Store(false)
		log.Print("fault: cleared")
		writeJSON(w, http.StatusOK, status())
	})
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, _ *http.Request) { writeJSON(w, http.StatusOK, status()) })

	addr, err := listenAddr(os.Getenv("LISTEN_ADDR"))
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("listening on %s", addr)
	srv := &http.Server{Addr: addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	log.Fatal(srv.ListenAndServe())
}

// defaultListenAddr is loopback: run outside a cluster, checkout's fault
// switches (POST /fault/...) are for this machine only. The cluster's
// manifests set LISTEN_ADDR=:8080, where the Service and the kubelet's
// probes reach the pod.
const defaultListenAddr = "127.0.0.1:8080"

// listenAddr is LISTEN_ADDR as host:port, or the default when it is empty.
func listenAddr(v string) (string, error) {
	if v == "" {
		return defaultListenAddr, nil
	}
	if _, port, err := net.SplitHostPort(v); err != nil || port == "" {
		return "", fmt.Errorf("LISTEN_ADDR %q is not host:port (\":8080\" for every interface)", v)
	}
	return v, nil
}

type order struct {
	ID     string  `json:"order_id"`
	Amount float64 `json:"amount"`
}

func handleCheckout(w http.ResponseWriter, r *http.Request) {
	var o order
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&o); err != nil || o.ID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "need order_id"})
		return
	}
	res, hop, err := place(o)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "hop": hop})
		return
	}
	writeJSON(w, http.StatusOK, res)
}

// place charges the order, then hands the confirmation to notifications.
func place(o order) (map[string]any, string, error) {
	how, hop, err := charge(o)
	if err != nil {
		failed.Add(1)
		return nil, hop, err
	}
	conf := confirm(o)
	return map[string]any{"status": how, "confirmation": conf}, "", nil
}

// charge pays through payments (or the simulated gateway), or queues the
// payment when the circuit is open. Returns "paid" or "queued".
func charge(o order) (string, string, error) {
	if circuitOpen.Load() {
		queued.Add(1)
		return "queued", "", nil
	}
	if gatewayDown.Load() {
		if probe != nil {
			_ = probe.Crash("payments-gateway", "checkout", errGateway)
		}
		return "", "checkout", errGateway
	}
	if !payments.flow() {
		paid.Add(1)
		return "paid", "", nil
	}
	body, _ := json.Marshal(map[string]any{"id": o.ID, "amount": o.Amount})
	err := call(payments.url+"/charge", body, 600*time.Millisecond, 2)
	if err != nil {
		dependencyDegraded("payments", err)
		return "", "payments", fmt.Errorf("payments: %w", err)
	}
	paid.Add(1)
	return "paid", "", nil
}

// confirm hands the confirmation to notifications: "sent", or "pending" when
// notifications doesn't take it (the order still succeeds).
func confirm(o order) string {
	if !notifications.flow() {
		confirmed.Add(1)
		return "sent"
	}
	body, _ := json.Marshal(map[string]any{"order_id": o.ID})
	if err := call(notifications.url+"/notify", body, 400*time.Millisecond, 1); err != nil {
		pending.Add(1)
		dependencyDegraded("notifications", err)
		return "pending"
	}
	confirmed.Add(1)
	return "sent"
}

// call POSTs body with a per-try timeout, retrying with backoff (100 ms,
// 200 ms, ...) on any error or non-2xx answer.
func call(url string, body []byte, timeout time.Duration, retries int) error {
	c := &http.Client{Timeout: timeout}
	var err error
	for try := 0; try <= retries; try++ {
		if try > 0 {
			time.Sleep(time.Duration(100<<(try-1)) * time.Millisecond)
		}
		var r *http.Response
		r, err = c.Post(url, "application/json", bytes.NewReader(body))
		if err != nil {
			continue
		}
		msg, _ := io.ReadAll(io.LimitReader(r.Body, 512))
		r.Body.Close()
		if r.StatusCode/100 == 2 {
			return nil
		}
		err = fmt.Errorf("%s: %s", r.Status, bytes.TrimSpace(msg))
	}
	return err
}

// dependencyDegraded reports a dependency's failure as context: not a crash
// of checkout, and no runbook acts on it.
func dependencyDegraded(name string, err error) {
	if probe == nil {
		return
	}
	reason := err.Error()
	if len(reason) > 200 {
		reason = reason[:200]
	}
	_ = probe.Signal(heals.Signal{Kind: "vital", Source: "dependency_degraded", Subject: name,
		Severity: "warning", Data: map[string]any{"reason": reason}})
}

func traffic() {
	for range time.Tick(500 * time.Millisecond) {
		n := orderSeq.Add(1)
		_, _, _ = place(order{ID: "co_" + strconv.FormatInt(n, 10), Amount: 10})
	}
}

func status() map[string]any {
	link := heals.Status{State: "off"}
	if probe != nil {
		link = probe.Status()
	}
	return map[string]any{
		"service": "checkout", "release": os.Getenv("RELEASE"),
		"payments": payments.mode(), "notifications": notifications.mode(),
		"gateway_down": gatewayDown.Load(), "circuit_open": circuitOpen.Load(),
		"paid": paid.Load(), "queued": queued.Load(), "failed": failed.Load(),
		"confirmed": confirmed.Load(), "confirmations_pending": pending.Load(),
		"heals_link": link.State, "tls": probe != nil && os.Getenv("HEALS_TLS_CERT") != "",
	}
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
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
	p, err := heals.New(cfg)
	if err != nil {
		log.Fatalf("heals: %v", err)
	}
	err = p.Remedy(heals.Remedy{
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
	p.Start(context.Background())
	return p
}
