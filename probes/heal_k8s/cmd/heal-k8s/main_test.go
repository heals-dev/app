package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestClientTLSNeedsAllOrNothing(t *testing.T) {
	if cfg, err := clientTLS("", "", "", ""); cfg != nil || err != nil {
		t.Fatalf("no flags: want plaintext, got %v %v", cfg, err)
	}
	for _, flags := range [][4]string{
		{"c.pem", "", "", ""},
		{"", "k.pem", "ca.pem", ""},
		{"", "", "ca.pem", ""},
		{"", "", "", "healer.internal"},
	} {
		if _, err := clientTLS(flags[0], flags[1], flags[2], flags[3]); err == nil {
			t.Errorf("flags %q: want an error, not plaintext", flags)
		}
	}
}

func TestClientTLSLoadsTheProfile(t *testing.T) {
	dir := t.TempDir()
	key, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "t"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, SignatureAlgorithm: x509.ECDSAWithSHA384,
	}
	der, _ := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	keyDER, _ := x509.MarshalPKCS8PrivateKey(key)
	write := func(name, kind string, b []byte) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: b}), 0o600); err != nil {
			t.Fatal(err)
		}
		return p
	}
	cert, k, ca := write("c.pem", "CERTIFICATE", der), write("k.pem", "PRIVATE KEY", keyDER), write("ca.pem", "CERTIFICATE", der)

	cfg, err := clientTLS(cert, k, ca, "healer.internal")
	if err != nil {
		t.Fatal(err)
	}
	if cfg.ServerName != "healer.internal" || cfg.MinVersion != 0x0304 || len(cfg.Certificates) != 1 {
		t.Fatalf("unexpected config: server %q min %x certs %d", cfg.ServerName, cfg.MinVersion, len(cfg.Certificates))
	}
}

func TestPinnedKeys(t *testing.T) {
	if keys, err := pinnedKeys(""); err != nil || len(keys) != 0 {
		t.Fatalf("no keys: %v %v", keys, err)
	}
	if _, err := pinnedKeys("/nonexistent.pub.json"); err == nil {
		t.Fatal("want an error for a missing key file")
	}
	dir := t.TempDir()
	p := filepath.Join(dir, "h.pub.json")
	_ = os.WriteFile(p, []byte(`{"key_id":"healer-1","algorithm":"ml-dsa-87","public":"AAEC"}`), 0o600)
	keys, err := pinnedKeys(p)
	if err != nil || keys["healer-1"].Algorithm != "ml-dsa-87" {
		t.Fatalf("keys %v err %v", keys, err)
	}
}
