package main

import "testing"

// Outside a cluster checkout listens on loopback; the manifests set
// LISTEN_ADDR=:8080 where the Service and probes need every interface.
func TestListenAddr(t *testing.T) {
	if got, err := listenAddr(""); err != nil || got != "127.0.0.1:8080" {
		t.Fatalf("default: %q %v", got, err)
	}
	for _, ok := range []string{":8080", "0.0.0.0:9000", "[::1]:8080"} {
		if got, err := listenAddr(ok); err != nil || got != ok {
			t.Errorf("%q: %q %v", ok, got, err)
		}
	}
	for _, bad := range []string{"8080", "localhost", "127.0.0.1:"} {
		if _, err := listenAddr(bad); err == nil {
			t.Errorf("%q: want an error", bad)
		}
	}
}
