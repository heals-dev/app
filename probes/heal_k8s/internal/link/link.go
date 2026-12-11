// Package link is heal-k8s's side of the probe link: the shared
// protocol/probelink, one link per patient (Manager), probe kind "k8s".
package link

import (
	"crypto/tls"

	"github.com/heals-dev/app/protocol/probelink"
)

// ProtocolVersion is the probe protocol version the link speaks.
const ProtocolVersion = probelink.ProtocolVersion

// Config, Link and Stats are the shared link's.
type (
	Config = probelink.Config
	Link   = probelink.Link
	Stats  = probelink.Stats
)

// Groups is the TLS key-exchange preference of the probe-link profile.
var Groups = probelink.Groups

// New returns a link for one patient, announcing itself as a k8s probe.
func New(cfg Config) *Link {
	if cfg.ProbeKind == "" {
		cfg.ProbeKind = "k8s"
	}
	return probelink.New(cfg)
}

// Profile is the probe-link TLS profile.
func Profile() *tls.Config { return probelink.Profile() }

// HealerID is the identity a healer's certificate carries, as a URI SAN.
const HealerID = probelink.HealerID

// ClientTLS loads a client certificate and the CA that pins the healer, and
// requires HealerID in the healer's certificate.
func ClientTLS(certFile, keyFile, caFile string) (*tls.Config, error) {
	return probelink.ClientTLS(certFile, keyFile, caFile)
}

// VerifyHealer requires id, instead of HealerID, in the healer's certificate.
func VerifyHealer(id string) func(tls.ConnectionState) error { return probelink.VerifyHealer(id) }
