package main

import (
	"context"
	"crypto/mldsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"neptone/internal/transport"
	"neptone/internal/transport/tlstest"
)

// fakeEnroll is an enrollment listener built from a disposable three-root lab
// and the server's own ServerBundle (so the chain it sends is the real shape:
// leaf + server root). mutate lets a test turn it malicious.
type fakeEnroll struct {
	lab     *tlstest.Lab
	bundle  *transport.ServerBundle
	addr    string
	hits    atomic.Int32
	api     string
	tlsCfg  *tls.Config
	mutate  func(m map[string]any)
	status  int
	problem string
}

func newFakeEnroll(t *testing.T, cfgFn func(*fakeEnroll) *tls.Config) *fakeEnroll {
	t.Helper()
	f := &fakeEnroll{lab: tlstest.NewLab(t, tlstest.Options{}), api: "localhost:9443"}
	f.bundle = f.lab.Bundle(t)
	f.tlsCfg = f.bundle.Enroll
	if cfgFn != nil {
		f.tlsCfg = cfgFn(f)
	}
	ln, err := tls.Listen("tcp", "127.0.0.1:0", f.tlsCfg)
	if err != nil {
		t.Fatal(err)
	}
	f.addr = ln.Addr().String()
	srv := &http.Server{Handler: http.HandlerFunc(f.serve)}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })
	return f
}

func (f *fakeEnroll) serve(w http.ResponseWriter, r *http.Request) {
	f.hits.Add(1)
	if f.status != 0 {
		w.Header().Set("X-Request-ID", "req-1")
		w.WriteHeader(f.status)
		io.WriteString(w, `{"code":"`+f.problem+`","request_id":"req-1"}`)
		return
	}
	var in struct{ Code, CSR_PEM string }
	var raw map[string]string
	json.NewDecoder(r.Body).Decode(&raw)
	in.Code, in.CSR_PEM = raw["code"], raw["csr_pem"]
	b, _ := pem.Decode([]byte(in.CSR_PEM))
	req, err := x509.ParseCertificateRequest(b.Bytes)
	if err != nil || req.CheckSignature() != nil {
		w.WriteHeader(400)
		io.WriteString(w, `{"code":"invalid_csr","request_id":"r"}`)
		return
	}
	chain, leaf, err := f.bundle.Issuer.IssueDevice(req.PublicKey.(*mldsa.PublicKey), "urn:neptone:device:test-phone", 24*time.Hour, time.Now())
	if err != nil {
		w.WriteHeader(503)
		return
	}
	m := map[string]any{
		"device_id": "d1", "account_id": "a1", "device_uri": "urn:neptone:device:test-phone",
		"certificate_chain_pem": string(chain), "server_ca_pem": string(f.bundle.ServerRootPEM()),
		"api_address": f.api, "server_name": f.lab.Name, "not_after": leaf.NotAfter.Unix(),
	}
	if f.mutate != nil {
		f.mutate(m)
	}
	w.WriteHeader(201)
	json.NewEncoder(w).Encode(m)
}

type testKey struct {
	k   *mldsa.PrivateKey
	csr string
}

func newTestKey(t *testing.T, code string) testKey {
	t.Helper()
	k, err := mldsa.GenerateKey(mldsa.MLDSA65())
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.CreateCertificateRequest(nil, &x509.CertificateRequest{SignatureAlgorithm: x509.MLDSA65}, k)
	if err != nil {
		t.Fatal(err)
	}
	return testKey{k, string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE REQUEST", Bytes: der}))}
}

func (f *fakeEnroll) request(k testKey) enrollRequest {
	pin := sha256.Sum256(f.lab.ServerRoot.Raw)
	return enrollRequest{
		ServerName: f.lab.Name, EnrollAddress: f.addr, APIAddress: f.api,
		ServerCASHA256: base64.RawURLEncoding.EncodeToString(pin[:]),
		Code:           strings.Repeat("a", 34), ExpiresAt: time.Now().Add(time.Hour).Unix(),
		CSRPEM: k.csr, PublicKey: base64.StdEncoding.EncodeToString(k.k.PublicKey().Bytes()),
		TimeoutMillis: 5000,
	}
}

func run(t *testing.T, f *fakeEnroll, rq enrollRequest) (*enrollResult, *failure) {
	t.Helper()
	return enroll(context.Background(), rq, time.Now)
}

func TestEnrollHappyPath(t *testing.T) {
	f := newFakeEnroll(t, nil)
	k := newTestKey(t, "")
	res, fl := run(t, f, f.request(k))
	if fl != nil {
		t.Fatal(fl)
	}
	if res.Status != 201 || res.Response.DeviceURI != "urn:neptone:device:test-phone" || !strings.Contains(res.RootPEM, "BEGIN CERTIFICATE") {
		t.Fatalf("unexpected result %+v", res)
	}
}

func expectKind(t *testing.T, fl *failure, kind string) {
	t.Helper()
	if fl == nil || fl.Kind != kind {
		t.Fatalf("want failure kind %q, got %+v", kind, fl)
	}
}

// Steps 3.x: the server is never sent a byte unless the handshake verified.
func TestEnrollRefusesUntrustedServers(t *testing.T) {
	k := newTestKey(t, "")
	t.Run("wrong root hash", func(t *testing.T) {
		f := newFakeEnroll(t, nil)
		rq := f.request(k)
		rq.ServerCASHA256 = base64.RawURLEncoding.EncodeToString(make([]byte, 32))
		_, fl := run(t, f, rq)
		expectKind(t, fl, "untrusted_server")
		if f.hits.Load() != 0 {
			t.Fatal("request reached the server")
		}
	})
	t.Run("name mismatch", func(t *testing.T) {
		f := newFakeEnroll(t, nil)
		rq := f.request(k)
		rq.ServerName = "other.example"
		_, fl := run(t, f, rq)
		expectKind(t, fl, "untrusted_server")
		if f.hits.Load() != 0 {
			t.Fatal("request reached the server")
		}
	})
	t.Run("root not sent", func(t *testing.T) {
		f := newFakeEnroll(t, func(f *fakeEnroll) *tls.Config {
			c := f.bundle.Enroll.Clone()
			cert := c.Certificates[0]
			cert.Certificate = cert.Certificate[:1]
			c.Certificates = []tls.Certificate{cert}
			return c
		})
		_, fl := run(t, f, f.request(k))
		expectKind(t, fl, "untrusted_server")
		if f.hits.Load() != 0 {
			t.Fatal("request reached the server")
		}
	})
	t.Run("too many certificates", func(t *testing.T) {
		f := newFakeEnroll(t, func(f *fakeEnroll) *tls.Config {
			c := f.bundle.Enroll.Clone()
			cert := c.Certificates[0]
			root := cert.Certificate[len(cert.Certificate)-1]
			extra := [][]byte{cert.Certificate[0]}
			for i := 0; i < 3; i++ {
				extra = append(extra, f.lab.Issuing.Raw)
			}
			cert.Certificate = append(extra, root)
			c.Certificates = []tls.Certificate{cert}
			return c
		})
		_, fl := run(t, f, f.request(k))
		expectKind(t, fl, "untrusted_server")
	})
	t.Run("classical chain", func(t *testing.T) {
		f := newFakeEnroll(t, func(f *fakeEnroll) *tls.Config {
			root, rk, err := transport.NewP384Root("evil root", 24*time.Hour)
			if err != nil {
				t.Fatal(err)
			}
			leaf, lk, err := transport.NewP384Server(root, rk, "localhost", time.Hour)
			if err != nil {
				t.Fatal(err)
			}
			return &tls.Config{MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{tls.X25519MLKEM768},
				Certificates: []tls.Certificate{{Certificate: [][]byte{leaf.Raw, root.Raw}, PrivateKey: lk, Leaf: leaf}}}
		})
		_, fl := run(t, f, f.request(k))
		if fl == nil || (fl.Kind != "untrusted_server" && fl.Kind != "tls") {
			t.Fatalf("classical chain accepted: %+v", fl)
		}
		if f.hits.Load() != 0 {
			t.Fatal("request reached the server")
		}
	})
	t.Run("classical key exchange", func(t *testing.T) {
		f := newFakeEnroll(t, func(f *fakeEnroll) *tls.Config {
			c := f.bundle.Enroll.Clone()
			c.CurvePreferences = []tls.CurveID{tls.X25519}
			c.VerifyConnection = nil
			return c
		})
		_, fl := run(t, f, f.request(k))
		expectKind(t, fl, "tls")
		if f.hits.Load() != 0 {
			t.Fatal("request reached the server")
		}
	})
	t.Run("TLS 1.2", func(t *testing.T) {
		f := newFakeEnroll(t, func(f *fakeEnroll) *tls.Config {
			c := f.bundle.Enroll.Clone()
			c.MinVersion, c.MaxVersion = tls.VersionTLS12, tls.VersionTLS12
			c.VerifyConnection = nil
			return c
		})
		_, fl := run(t, f, f.request(k))
		expectKind(t, fl, "tls")
	})
	t.Run("unreachable", func(t *testing.T) {
		f := newFakeEnroll(t, nil)
		rq := f.request(k)
		ln, _ := net.Listen("tcp", "127.0.0.1:0")
		rq.EnrollAddress = ln.Addr().String()
		ln.Close()
		_, fl := run(t, f, rq)
		expectKind(t, fl, "network")
	})
	t.Run("closed before the handshake (connection budget)", func(t *testing.T) {
		f := newFakeEnroll(t, nil)
		rq := f.request(k)
		ln, _ := net.Listen("tcp", "127.0.0.1:0")
		defer ln.Close()
		go func() {
			for {
				c, err := ln.Accept()
				if err != nil {
					return
				}
				c.Close()
			}
		}()
		rq.EnrollAddress = ln.Addr().String()
		_, fl := run(t, f, rq)
		expectKind(t, fl, "network")
	})
}

// Step 5: every response field is checked against the request and the pin.
func TestEnrollRejectsTamperedResponses(t *testing.T) {
	other := tlstest.NewLab(t, tlstest.Options{})
	otherIssuer := other.Bundle(t).Issuer
	k := newTestKey(t, "")
	stranger := newTestKey(t, "")
	cases := map[string]func(f *fakeEnroll, m map[string]any){
		"server_name":         func(f *fakeEnroll, m map[string]any) { m["server_name"] = "evil.example" },
		"api_address":         func(f *fakeEnroll, m map[string]any) { m["api_address"] = "evil.example:443" },
		"server_ca_pem other": func(f *fakeEnroll, m map[string]any) { m["server_ca_pem"] = string(tlstest.PEM(other.ServerRoot)) },
		"server_ca_pem twice": func(f *fakeEnroll, m map[string]any) {
			m["server_ca_pem"] = m["server_ca_pem"].(string) + m["server_ca_pem"].(string)
		},
		"leaf only": func(f *fakeEnroll, m map[string]any) {
			c, _ := parsePEMCerts(m["certificate_chain_pem"].(string))
			m["certificate_chain_pem"] = pemOf(c[:1])
		},
		"extra certificate": func(f *fakeEnroll, m map[string]any) {
			m["certificate_chain_pem"] = m["certificate_chain_pem"].(string) + string(tlstest.PEM(f.lab.ListenerRoot))
		},
		"someone else's key": func(f *fakeEnroll, m map[string]any) {
			chain, _, _ := f.bundle.Issuer.IssueDevice(stranger.k.PublicKey(), "urn:neptone:device:test-phone", time.Hour, time.Now())
			m["certificate_chain_pem"] = string(chain)
		},
		"device_uri": func(f *fakeEnroll, m map[string]any) { m["device_uri"] = "urn:neptone:device:other" },
		"not_after":  func(f *fakeEnroll, m map[string]any) { m["not_after"] = m["not_after"].(int64) + 1 },
		"wrong issuer": func(f *fakeEnroll, m map[string]any) {
			chain, _, _ := otherIssuer.IssueDevice(k.k.PublicKey(), "urn:neptone:device:test-phone", time.Hour, time.Now())
			c, _ := parsePEMCerts(string(chain))
			mine, _ := parsePEMCerts(m["certificate_chain_pem"].(string))
			m["certificate_chain_pem"] = pemOf([]*x509.Certificate{c[0], mine[1]})
		},
		"server leaf as device": func(f *fakeEnroll, m map[string]any) {
			leaf, _ := transport.SignLeaf(f.lab.Issuing, f.lab.IssuingKey, k.k.Public(), true, "localhost", time.Hour)
			m["certificate_chain_pem"] = pemOf([]*x509.Certificate{leaf, f.lab.Issuing})
		},
		"unknown member":    func(f *fakeEnroll, m map[string]any) { m["role"] = "operator" },
		"missing device_id": func(f *fakeEnroll, m map[string]any) { delete(m, "device_id") },
	}
	for name, mut := range cases {
		t.Run(name, func(t *testing.T) {
			f := newFakeEnroll(t, nil)
			f.mutate = func(m map[string]any) { mut(f, m) }
			_, fl := run(t, f, f.request(k))
			expectKind(t, fl, "verify")
		})
	}
}

func TestEnrollMapsServerProblems(t *testing.T) {
	for status, code := range map[int]string{400: "invalid_csr", 403: "enrollment_refused", 429: "rate_limited", 503: "issuer_unavailable"} {
		f := newFakeEnroll(t, nil)
		f.status, f.problem = status, code
		_, fl := run(t, f, f.request(newTestKey(t, "")))
		if fl == nil || fl.Kind != "http" || fl.Status != status || fl.Code != code || fl.RequestID != "req-1" {
			t.Fatalf("%d: got %+v", status, fl)
		}
	}
}

func TestEnrollRefusesExpiredCodeLocally(t *testing.T) {
	f := newFakeEnroll(t, nil)
	rq := f.request(newTestKey(t, ""))
	rq.ExpiresAt = time.Now().Add(-time.Second).Unix()
	_, fl := run(t, f, rq)
	expectKind(t, fl, "invalid_input")
	if f.hits.Load() != 0 {
		t.Fatal("contacted server with an expired code")
	}
}
