// checkout is a tiny service for the heals polyglot playground. Its FAULT
// environment variable makes it misbehave, so heals has something to heal:
//
//	FAULT=crash  panic a few seconds after starting (a crash loop on Kubernetes)
//	FAULT=oom    allocate memory until the container is OOM-killed
//	(unset)      serve /healthz and /checkout normally
package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
	"time"
)

func main() {
	fault := os.Getenv("FAULT")
	log.Printf("checkout starting, fault=%q", fault)

	switch fault {
	case "crash":
		go func() {
			time.Sleep(3 * time.Second)
			panic("checkout: cannot reach the order database (injected fault)")
		}()
	case "oom":
		go leak()
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) { fmt.Fprintln(w, "ok") })
	mux.HandleFunc("/checkout", func(w http.ResponseWriter, _ *http.Request) { fmt.Fprintln(w, `{"status":"paid"}`) })
	srv := &http.Server{Addr: ":8080", Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	log.Fatal(srv.ListenAndServe())
}

// leak keeps memory reachable so the container hits its memory limit.
func leak() {
	var hoard [][]byte
	for {
		chunk := make([]byte, 8<<20)
		for i := range chunk {
			chunk[i] = byte(i)
		}
		hoard = append(hoard, chunk)
		time.Sleep(100 * time.Millisecond)
	}
}
