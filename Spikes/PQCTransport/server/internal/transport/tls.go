package transport

import (
	"bytes"
	"crypto/mldsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"io"
	"net"
	"os"
	"regexp"
	"time"
)

var deviceURI = regexp.MustCompile(`^urn:neptone:device:[a-z0-9][a-z0-9-]{0,62}$`)

var collectorURI = regexp.MustCompile(`^urn:neptone:collector:[a-z0-9][a-z0-9-]{0,62}$`)

func IsDevice(s string) bool    { return deviceURI.MatchString(s) }
func IsCollector(s string) bool { return collectorURI.MatchString(s) }

func ml65(c *x509.Certificate) bool {
	p, ok := c.PublicKey.(*mldsa.PublicKey)
	return ok && p.Parameters() == mldsa.MLDSA65() && c.SignatureAlgorithm == x509.MLDSA65
}
func verifyPath(chain []*x509.Certificate, server bool, name string, now time.Time) error {
	return verifyPathIdentity(chain, server, name, now, deviceURI)
}

func verifyPathIdentity(chain []*x509.Certificate, server bool, name string, now time.Time, clientURI *regexp.Regexp) error {
	if len(chain) < 2 {
		return errors.New("expected private CA chain")
	}
	for i, c := range chain {
		if !ml65(c) || now.Before(c.NotBefore) || !now.Before(c.NotAfter) || (i > 0 && !c.IsCA) {
			return errors.New("invalid ML-DSA-65 path")
		}
	}
	leaf := chain[0]
	eku := x509.ExtKeyUsageClientAuth
	if server {
		eku = x509.ExtKeyUsageServerAuth
	}
	if leaf.IsCA || len(leaf.ExtKeyUsage) != 1 || leaf.ExtKeyUsage[0] != eku || len(leaf.UnknownExtKeyUsage) != 0 || leaf.KeyUsage&x509.KeyUsageDigitalSignature == 0 {
		return errors.New("invalid leaf usage")
	}
	if server {
		if len(leaf.DNSNames) == 0 || len(leaf.IPAddresses) != 0 || len(leaf.URIs) != 0 || leaf.VerifyHostname(name) != nil {
			return errors.New("invalid server SAN")
		}
	} else if len(leaf.URIs) != 1 || !clientURI.MatchString(leaf.URIs[0].String()) || len(leaf.DNSNames) != 0 || len(leaf.IPAddresses) != 0 || len(leaf.EmailAddresses) != 0 {
		return errors.New("invalid client SAN")
	}
	return nil
}

func bounded(path string) ([]byte, error) {
	f, e := os.Open(path)
	if e != nil {
		return nil, e
	}
	defer f.Close()
	b, e := io.ReadAll(io.LimitReader(f, 262145))
	if e != nil {
		return nil, e
	}
	if len(b) > 262144 {
		return nil, errors.New("TLS material too large")
	}
	return b, nil
}
func loadPool(path string) (*x509.CertPool, map[[32]byte]bool, error) {
	b, e := bounded(path)
	if e != nil {
		return nil, nil, e
	}
	pool := x509.NewCertPool()
	identities := map[[32]byte]bool{}
	n := 0
	for len(bytes.TrimSpace(b)) > 0 {
		b = bytes.TrimSpace(b)
		if !bytes.HasPrefix(b, []byte("-----BEGIN CERTIFICATE-----")) {
			return nil, nil, errors.New("invalid CA PEM")
		}
		p, rest := pem.Decode(b)
		if p == nil || p.Type != "CERTIFICATE" {
			return nil, nil, errors.New("invalid CA PEM")
		}
		c, e := x509.ParseCertificate(p.Bytes)
		if e != nil || !ml65(c) || !c.IsCA || c.KeyUsage&x509.KeyUsageCertSign == 0 || !bytes.Equal(c.RawIssuer, c.RawSubject) || c.CheckSignatureFrom(c) != nil {
			return nil, nil, errors.New("invalid configured CA")
		}
		pool.AddCert(c)
		identities[sha256.Sum256(c.RawSubjectPublicKeyInfo)] = true
		n++
		b = rest
	}
	if n == 0 {
		return nil, nil, errors.New("empty CA pool")
	}
	return pool, identities, nil
}

// Load validates the local presented chain separately from the peer trust pool.
func Load(certPath, keyPath, ownRoot, peerRoot, name string, server bool) (*tls.Config, error) {
	return load(certPath, keyPath, ownRoot, peerRoot, name, server, deviceURI)
}

// LoadCollector accepts only collector identities, so reusing an enrolled
// listener's certificate as an outbound credential fails before dialing.
func LoadCollector(certPath, keyPath, ownRoot, peerRoot, name string) (*tls.Config, error) {
	return load(certPath, keyPath, ownRoot, peerRoot, name, false, collectorURI)
}

func load(certPath, keyPath, ownRoot, peerRoot, name string, server bool, idPattern *regexp.Regexp) (*tls.Config, error) {
	a, e := bounded(certPath)
	if e != nil {
		return nil, e
	}
	b, e := bounded(keyPath)
	if e != nil {
		return nil, e
	}
	cert, e := tls.X509KeyPair(a, b)
	if e != nil {
		return nil, e
	}
	own, ownIDs, e := loadPool(ownRoot)
	if e != nil {
		return nil, e
	}
	peers, peerIDs, e := loadPool(peerRoot)
	if e != nil {
		return nil, e
	}
	for id := range ownIDs {
		if peerIDs[id] {
			return nil, errors.New("server and client roots must have distinct keys")
		}
	}
	inter := x509.NewCertPool()
	for _, raw := range cert.Certificate[1:] {
		c, e := x509.ParseCertificate(raw)
		if e != nil || !ml65(c) || !c.IsCA {
			return nil, errors.New("invalid presented intermediate")
		}
		inter.AddCert(c)
	}
	eku := x509.ExtKeyUsageClientAuth
	if server {
		eku = x509.ExtKeyUsageServerAuth
	}
	opts := x509.VerifyOptions{Roots: own, Intermediates: inter, KeyUsages: []x509.ExtKeyUsage{eku}}
	if server {
		opts.DNSName = name
	}
	chains, e := cert.Leaf.Verify(opts)
	if e != nil {
		return nil, e
	}
	for _, ch := range chains {
		if e = verifyPathIdentity(ch, server, name, time.Now(), idPattern); e != nil {
			return nil, e
		}
	}
	return Config(cert, peers, name, server), nil
}
func Config(cert tls.Certificate, peers *x509.CertPool, name string, server bool) *tls.Config {
	return config(cert, peers, name, server, deviceURI)
}

func config(cert tls.Certificate, peers *x509.CertPool, name string, server bool, clientIdentity *regexp.Regexp) *tls.Config {
	cert.SupportedSignatureAlgorithms = []tls.SignatureScheme{tls.MLDSA65}
	cfg := &tls.Config{
		MinVersion: tls.VersionTLS13, MaxVersion: tls.VersionTLS13,
		CurvePreferences: []tls.CurveID{tls.X25519MLKEM768},
		Certificates:     []tls.Certificate{cert}, SessionTicketsDisabled: true, NextProtos: []string{"http/1.1"},
		VerifyConnection: func(cs tls.ConnectionState) error {
			if cs.Version != tls.VersionTLS13 || cs.CurveID != tls.X25519MLKEM768 || cs.DidResume || len(cs.VerifiedChains) == 0 {
				return errors.New("TLS policy mismatch")
			}
			for _, p := range cs.PeerCertificates {
				if !ml65(p) {
					return errors.New("mixed peer certificates")
				}
			}
			for _, ch := range cs.VerifiedChains {
				if e := verifyPathIdentity(ch, !server, name, time.Now(), clientIdentity); e != nil {
					return e
				}
			}
			return nil
		},
	}
	if server {
		cfg.ClientAuth = tls.RequireAndVerifyClientCert
		cfg.ClientCAs = peers
	} else {
		cfg.RootCAs = peers
		cfg.ServerName = name
	}
	return cfg
}
func SelfTest() error {
	s, c, e := Disposable()
	if e != nil {
		return e
	}
	a, b := net.Pipe()
	defer a.Close()
	defer b.Close()
	_ = a.SetDeadline(time.Now().Add(5 * time.Second))
	_ = b.SetDeadline(time.Now().Add(5 * time.Second))
	done := make(chan error, 1)
	go func() { done <- tls.Server(a, s).Handshake() }()
	if e = tls.Client(b, c).Handshake(); e != nil {
		return e
	}
	return <-done
}
