// loadgen places orders with the shop at a steady rate and keeps end-to-end
// numbers: orders placed, succeeded, failed, latency, and where failures
// happened. It is not a patient and reports nothing to heals.
//
//	ORDERS_URL   the orders service (default http://orders.shop-orders.svc)
//	RATE         orders per second (default 4)
//	TIMEOUT      per order, e.g. 4s (default)
//
// GET /stats: the last 10 s ("window") and everything since start ("total"):
// placed, succeeded, failed, success rate, p50/p95 latency (ms), succeeded
// orders whose confirmation is pending, failures by hop (the service that
// failed: orders, checkout or payments; "client" for a timeout here).
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"slices"
	"strconv"
	"sync"
	"time"
)

type result struct {
	at      time.Time
	ok      bool
	latency time.Duration
	hop     string
	pending bool // succeeded, confirmation pending
}

var (
	mu      sync.Mutex
	recent  []result // the last 60 s
	total   = map[string]int{}
	started = time.Now()
)

func main() {
	url := env("ORDERS_URL", "http://orders.shop-orders.svc")
	rate, _ := strconv.ParseFloat(env("RATE", "4"), 64)
	timeout, _ := time.ParseDuration(env("TIMEOUT", "4s"))
	client := &http.Client{Timeout: timeout}
	log.Printf("loadgen: %.1f orders/s to %s", rate, url)

	go func() {
		n := 0
		for range time.Tick(time.Duration(float64(time.Second) / rate)) {
			n++
			go place(client, url, n)
		}
	}()

	http.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok\n")) })
	http.HandleFunc("GET /stats", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(stats())
	})
	srv := &http.Server{Addr: ":8080", ReadHeaderTimeout: 5 * time.Second}
	log.Fatal(srv.ListenAndServe())
}

func place(c *http.Client, url string, n int) {
	body, _ := json.Marshal(map[string]any{"order_id": fmt.Sprintf("lg_%d_%d", started.Unix(), n), "amount": 10 + n%90})
	t0 := time.Now()
	r := result{at: t0}
	resp, err := c.Post(url+"/orders", "application/json", bytes.NewReader(body))
	r.latency = time.Since(t0)
	if err != nil {
		r.hop = "client"
	} else {
		var m map[string]any
		_ = json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&m)
		resp.Body.Close()
		if resp.StatusCode == http.StatusOK {
			r.ok = true
			r.pending = m["confirmation"] == "pending"
		} else if h, _ := m["hop"].(string); h != "" {
			r.hop = h
		} else {
			r.hop = "orders"
		}
	}
	mu.Lock()
	defer mu.Unlock()
	recent = append(recent, r)
	total["placed"]++
	if r.ok {
		total["succeeded"]++
		if r.pending {
			total["confirmations_pending"]++
		}
	} else {
		total["failed"]++
		total["failed_at_"+r.hop]++
	}
	cut := time.Now().Add(-60 * time.Second)
	i := 0
	for i < len(recent) && recent[i].at.Before(cut) {
		i++
	}
	recent = recent[i:]
}

func stats() map[string]any {
	mu.Lock()
	defer mu.Unlock()
	cut := time.Now().Add(-10 * time.Second)
	w := map[string]any{}
	var lat []float64
	placed, ok, pending := 0, 0, 0
	byHop := map[string]int{}
	for _, r := range recent {
		if r.at.Before(cut) {
			continue
		}
		placed++
		lat = append(lat, float64(r.latency.Microseconds())/1000)
		if r.ok {
			ok++
			if r.pending {
				pending++
			}
		} else {
			byHop[r.hop]++
		}
	}
	slices.Sort(lat)
	w["seconds"] = 10
	w["placed"] = placed
	w["succeeded"] = ok
	w["failed"] = placed - ok
	w["confirmations_pending"] = pending
	w["failed_by_hop"] = byHop
	w["success_rate"] = 0.0
	if placed > 0 {
		w["success_rate"] = float64(ok) / float64(placed)
	}
	w["p50_ms"] = pct(lat, 0.50)
	w["p95_ms"] = pct(lat, 0.95)
	return map[string]any{"window": w, "total": total, "uptime_s": int(time.Since(started).Seconds())}
}

func pct(sorted []float64, p float64) float64 {
	if len(sorted) == 0 {
		return 0
	}
	return float64(int(sorted[int(p*float64(len(sorted)-1))]*10)) / 10
}

func env(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}
