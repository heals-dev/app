package link

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"

	healsv1 "github.com/heals-dev/app/protocol/gen/go/heals/v1"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/peer"
)

// testCA is a throwaway P-384 CA (SHA-384 signatures), as the profile expects.
type testCA struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
	dir  string
}

func newCA(t *testing.T) *testCA {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "heals test CA"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
		SignatureAlgorithm: x509.ECDSAWithSHA384,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, _ := x509.ParseCertificate(der)
	ca := &testCA{cert: cert, key: key, dir: t.TempDir()}
	ca.write(t, "ca.crt", "CERTIFICATE", der)
	return ca
}

func (ca *testCA) write(t *testing.T, name, kind string, der []byte) string {
	t.Helper()
	path := filepath.Join(ca.dir, name)
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// leaf issues a P-384 certificate for DNS name host and/or a SPIFFE URI.
func (ca *testCA) leaf(t *testing.T, name, host, uri string) (certFile, keyFile string) {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: name},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage:           x509.KeyUsageDigitalSignature,
		ExtKeyUsage:        []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
		SignatureAlgorithm: x509.ECDSAWithSHA384,
	}
	if host != "" {
		tmpl.DNSNames = []string{host}
	}
	if uri != "" {
		u, _ := url.Parse(uri)
		tmpl.URIs = []*url.URL{u}
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, ca.cert, &key.PublicKey, ca.key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, _ := x509.MarshalECPrivateKey(key)
	return ca.write(t, name+".crt", "CERTIFICATE", der), ca.write(t, name+".key", "EC PRIVATE KEY", keyDER)
}

// tlsHealer accepts Hello and reports the negotiated TLS state of each stream.
type tlsHealer struct {
	healsv1.UnimplementedProbeLinkServer
	states chan tls.ConnectionState
}

func (h *tlsHealer) Connect(stream grpc.BidiStreamingServer[healsv1.ProbeMessage, healsv1.HealerMessage]) error {
	if p, ok := peer.FromContext(stream.Context()); ok {
		if info, ok := p.AuthInfo.(credentials.TLSInfo); ok {
			h.states <- info.State
		}
	}
	if _, err := stream.Recv(); err != nil {
		return nil
	}
	w := &healsv1.Welcome{SessionId: "tls", MaxBatchSize: 10, HeartbeatSeconds: 60}
	_ = stream.Send(&healsv1.HealerMessage{Body: &healsv1.HealerMessage_Welcome{Welcome: w}})
	<-stream.Context().Done()
	return nil
}

func startTLSHealer(t *testing.T, ca *testCA) (*tlsHealer, string) {
	t.Helper()
	certFile, keyFile := ca.leaf(t, "healer", "localhost", "")
	cert, err := tls.LoadX509KeyPair(certFile, keyFile)
	if err != nil {
		t.Fatal(err)
	}
	clients := x509.NewCertPool()
	clients.AddCert(ca.cert)
	cfg := Profile()
	cfg.Certificates = []tls.Certificate{cert}
	cfg.ClientCAs = clients
	cfg.ClientAuth = tls.RequireAndVerifyClientCert

	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	h := &tlsHealer{states: make(chan tls.ConnectionState, 4)}
	srv := grpc.NewServer(grpc.Creds(credentials.NewTLS(cfg)))
	healsv1.RegisterProbeLinkServer(srv, h)
	go func() { _ = srv.Serve(lis) }()
	t.Cleanup(srv.Stop)
	return h, lis.Addr().String()
}

func TestProfileIsTLS13WithHybridPQFirst(t *testing.T) {
	p := Profile()
	if p.MinVersion != tls.VersionTLS13 || p.MaxVersion != tls.VersionTLS13 {
		t.Errorf("versions: %x-%x", p.MinVersion, p.MaxVersion)
	}
	if p.CurvePreferences[0] != tls.SecP384r1MLKEM1024 || p.CurvePreferences[1] != tls.CurveP384 || len(p.CurvePreferences) != 2 {
		t.Errorf("groups: %v", p.CurvePreferences)
	}
}

func TestMutualTLSNegotiatesHybridPostQuantumKeyExchange(t *testing.T) {
	ca := newCA(t)
	h, addr := startTLSHealer(t, ca)
	certFile, keyFile := ca.leaf(t, "probe", "", "spiffe://heals.dev/probe/k8s")

	tlsCfg, err := ClientTLS(certFile, keyFile, filepath.Join(ca.dir, "ca.crt"))
	if err != nil {
		t.Fatal(err)
	}
	tlsCfg.ServerName = "localhost"
	cfg := testConfig(addr)
	cfg.TLS = tlsCfg
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	l := New(cfg)
	go l.Run(ctx)

	select {
	case st := <-h.states:
		if st.Version != tls.VersionTLS13 {
			t.Errorf("version: %x", st.Version)
		}
		if st.CurveID != tls.SecP384r1MLKEM1024 {
			t.Errorf("key exchange: got %v, want SecP384r1MLKEM1024", st.CurveID)
		}
		if len(st.PeerCertificates) == 0 || st.PeerCertificates[0].URIs[0].String() != "spiffe://heals.dev/probe/k8s" {
			t.Errorf("client identity not presented")
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("no TLS connection; link stats %+v", l.Stats())
	}
	waitStatus(t, l, "ready")
}

func TestHealerRefusesAProbeWithoutACertificate(t *testing.T) {
	ca := newCA(t)
	h, addr := startTLSHealer(t, ca)

	roots := x509.NewCertPool()
	roots.AddCert(ca.cert)
	noCert := Profile()
	noCert.RootCAs = roots
	noCert.ServerName = "localhost"

	cfg := testConfig(addr)
	cfg.TLS = noCert
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	l := New(cfg)
	go l.Run(ctx)

	time.Sleep(500 * time.Millisecond)
	if l.Stats().Status == "ready" {
		t.Fatal("a probe without a client certificate must not get a session")
	}
	select {
	case <-h.states:
		t.Fatal("handler reached without a client certificate")
	default:
	}
}

func TestClientTLSErrors(t *testing.T) {
	if _, err := ClientTLS("/nope.crt", "/nope.key", "/nope.ca"); err == nil {
		t.Error("missing certificate: want an error")
	}
	ca := newCA(t)
	certFile, keyFile := ca.leaf(t, "p", "", "spiffe://heals.dev/probe/x")
	if _, err := ClientTLS(certFile, keyFile, "/nope.ca"); err == nil {
		t.Error("missing CA: want an error")
	}
	empty := filepath.Join(ca.dir, "empty.pem")
	_ = os.WriteFile(empty, []byte("not pem"), 0o600)
	if _, err := ClientTLS(certFile, keyFile, empty); err == nil {
		t.Error("CA without certificates: want an error")
	}
}
