// Package main is built with -buildmode=c-archive into NeptoneTLS.xcframework.
// It carries NeptoneD's own TLS client policy (internal/transport.Config,
// unchanged) into the iOS app and exposes it as a loopback HTTP/1.1 proxy on
// 127.0.0.1 guarded by a per-start random secret. The device private key never
// enters Go: tls.Certificate.PrivateKey is a crypto.Signer that calls back into
// Swift (CryptoKit MLDSA65 or SecureEnclave.MLDSA65) for each CertificateVerify.
package main

/*
#include <stdlib.h>
#include "neptonetls_callbacks.h"
*/
import "C"

import (
	"context"
	"crypto"
	"crypto/mldsa"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"
	"sync"
	"time"
	"unsafe"

	"neptone/internal/transport"
)

func main() {} // required by c-archive

// ---------------------------------------------------------------- signer

type swiftSigner struct {
	pub *mldsa.PublicKey
	fn  C.nt_sign_fn
	ctx unsafe.Pointer
}

func (s *swiftSigner) Public() crypto.PublicKey { return s.pub }

func (s *swiftSigner) Sign(_ io.Reader, msg []byte, opts crypto.SignerOpts) ([]byte, error) {
	if opts != nil && opts.HashFunc() != 0 {
		return nil, errors.New("neptonetls: ML-DSA signer expects the full message (no pre-hash)")
	}
	if o, ok := opts.(*mldsa.Options); ok && o != nil && len(o.Context) != 0 {
		return nil, errors.New("neptonetls: non-empty ML-DSA context not supported")
	}
	sig := make([]byte, mldsa.MLDSA65().SignatureSize()+64)
	var n C.size_t
	var mp *C.uint8_t
	if len(msg) > 0 {
		mp = (*C.uint8_t)(unsafe.Pointer(&msg[0]))
	}
	rc := C.nt_call_sign(s.fn, s.ctx, mp, C.size_t(len(msg)), (*C.uint8_t)(unsafe.Pointer(&sig[0])), C.size_t(len(sig)), &n)
	if rc != 0 {
		return nil, fmt.Errorf("neptonetls: Swift signer failed (rc=%d)", int(rc))
	}
	sig = sig[:int(n)]
	// Defence in depth: never put a signature on the wire that Go would not accept.
	if err := mldsa.Verify(s.pub, msg, sig, nil); err != nil {
		return nil, fmt.Errorf("neptonetls: Swift signature does not verify: %w", err)
	}
	signCount.Add(1)
	return sig, nil
}

// ---------------------------------------------------------------- proxy

type startConfig struct {
	Upstream       string   `json:"upstream"`         // host:port to dial, e.g. 127.0.0.1:8443
	ServerName     string   `json:"server_name"`      // DNS name verified in the server cert, e.g. localhost
	ServerRootsPEM string   `json:"server_roots_pem"` // server CA(s)
	ChainDER       []string `json:"chain_der"`        // base64 client chain, leaf first
	PublicKey      string   `json:"public_key"`       // base64 raw ML-DSA-65 public key of the signer
	Listen         string   `json:"listen"`           // default 127.0.0.1:0
}

type stats struct {
	mu                 sync.Mutex
	Handshakes         int       `json:"handshakes"`
	HandshakeFailures  int       `json:"handshake_failures"`
	HandshakeMillis    []float64 `json:"handshake_ms"`
	LastVersion        string    `json:"last_version"`
	LastGroup          string    `json:"last_group"`
	LastCipher         string    `json:"last_cipher"`
	LastError          string    `json:"last_error"`
	LastPeerSubject    string    `json:"last_peer_subject"`
	LastPeerSigAlg     string    `json:"last_peer_sigalg"`
	SignaturesProduced int64     `json:"signatures_produced"`
}

type proxy struct {
	token string
	cfg   *tls.Config
	ln    net.Listener
	srv   *http.Server
	tr    *http.Transport
	rp    *httputil.ReverseProxy
	st    stats
}

var (
	mu        sync.Mutex
	instances = map[int]*proxy{}
	nextID    = 1
	signCount atomicCounter
)

type atomicCounter struct {
	mu sync.Mutex
	n  int64
}

func (a *atomicCounter) Add(d int64) { a.mu.Lock(); a.n += d; a.mu.Unlock() }
func (a *atomicCounter) Load() int64 { a.mu.Lock(); defer a.mu.Unlock(); return a.n }

func (p *proxy) dialTLS(ctx context.Context, network, addr string) (net.Conn, error) {
	d := net.Dialer{Timeout: 10 * time.Second}
	raw, err := d.DialContext(ctx, network, addr)
	if err != nil {
		return nil, err
	}
	start := time.Now()
	tc := tls.Client(raw, p.cfg)
	err = tc.HandshakeContext(ctx)
	ms := float64(time.Since(start).Microseconds()) / 1000
	p.st.mu.Lock()
	defer p.st.mu.Unlock()
	if err != nil {
		p.st.HandshakeFailures++
		p.st.LastError = err.Error()
		raw.Close()
		return nil, err
	}
	cs := tc.ConnectionState()
	p.st.Handshakes++
	p.st.HandshakeMillis = append(p.st.HandshakeMillis, ms)
	if len(p.st.HandshakeMillis) > 200 {
		p.st.HandshakeMillis = p.st.HandshakeMillis[1:]
	}
	p.st.LastVersion = tls.VersionName(cs.Version)
	p.st.LastGroup = cs.CurveID.String()
	p.st.LastCipher = tls.CipherSuiteName(cs.CipherSuite)
	if len(cs.PeerCertificates) > 0 {
		p.st.LastPeerSubject = strings.Join(cs.PeerCertificates[0].DNSNames, ",")
		p.st.LastPeerSigAlg = cs.PeerCertificates[0].SignatureAlgorithm.String()
	}
	return tc, nil
}

func (p *proxy) authorized(r *http.Request) bool {
	prefix := "/_t/" + p.token + "/"
	if len(r.URL.Path) >= len(prefix) && subtle.ConstantTimeCompare([]byte(r.URL.Path[:len(prefix)]), []byte(prefix)) == 1 {
		r.URL.Path = r.URL.Path[len(prefix)-1:]
		r.URL.RawPath = ""
		return true
	}
	return subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+p.token)) == 1
}

func (p *proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if !p.authorized(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	r.Header.Del("Authorization")
	if r.URL.Path == "/_neptone/stats" {
		p.st.mu.Lock()
		p.st.SignaturesProduced = signCount.Load()
		b, _ := json.Marshal(&p.st)
		p.st.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		w.Write(b)
		return
	}
	p.rp.ServeHTTP(w, r)
}

func start(cfgJSON string, fn C.nt_sign_fn, ctx unsafe.Pointer) (int, string, error) {
	var sc startConfig
	if err := json.Unmarshal([]byte(cfgJSON), &sc); err != nil {
		return 0, "", err
	}
	if sc.Listen == "" {
		sc.Listen = "127.0.0.1:0"
	}
	if h, _, err := net.SplitHostPort(sc.Listen); err != nil || net.ParseIP(h) == nil || !net.ParseIP(h).IsLoopback() {
		return 0, "", errors.New("listen address must be loopback")
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM([]byte(sc.ServerRootsPEM)) {
		return 0, "", errors.New("no server roots")
	}
	var chain [][]byte
	for _, s := range sc.ChainDER {
		b, err := base64.StdEncoding.DecodeString(s)
		if err != nil {
			return 0, "", err
		}
		chain = append(chain, b)
	}
	if len(chain) == 0 {
		return 0, "", errors.New("empty client chain")
	}
	leaf, err := x509.ParseCertificate(chain[0])
	if err != nil {
		return 0, "", fmt.Errorf("client leaf: %w", err)
	}
	pubRaw, err := base64.StdEncoding.DecodeString(sc.PublicKey)
	if err != nil {
		return 0, "", err
	}
	pub, err := mldsa.NewPublicKey(mldsa.MLDSA65(), pubRaw)
	if err != nil {
		return 0, "", fmt.Errorf("signer public key: %w", err)
	}
	if lp, ok := leaf.PublicKey.(*mldsa.PublicKey); !ok || !lp.Equal(pub) {
		return 0, "", errors.New("client certificate does not match signer key")
	}
	cert := tls.Certificate{Certificate: chain, PrivateKey: &swiftSigner{pub: pub, fn: fn, ctx: ctx}, Leaf: leaf}
	// NeptoneD's policy, verbatim: TLS 1.3 only, X25519MLKEM768 only, mldsa65
	// only, no tickets, http/1.1, server chain+SAN checked in VerifyConnection.
	cfg := transport.Config(cert, roots, sc.ServerName, false)

	tok := make([]byte, 32)
	if _, err := rand.Read(tok); err != nil {
		return 0, "", err
	}
	p := &proxy{token: hex.EncodeToString(tok), cfg: cfg}
	p.tr = &http.Transport{
		DialTLSContext:        p.dialTLS,
		ForceAttemptHTTP2:     false,
		MaxIdleConnsPerHost:   6,
		IdleConnTimeout:       60 * time.Second,
		ResponseHeaderTimeout: 30 * time.Second,
		DisableCompression:    true,
	}
	up := &url.URL{Scheme: "https", Host: sc.Upstream}
	p.rp = &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(up)
			pr.Out.Host = sc.ServerName
		},
		Transport:     p.tr,
		FlushInterval: -1,
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			w.Header().Set("X-Neptone-Transport-Error", err.Error())
			http.Error(w, "upstream: "+err.Error(), http.StatusBadGateway)
		},
	}
	ln, err := net.Listen("tcp", sc.Listen)
	if err != nil {
		return 0, "", err
	}
	p.ln = ln
	p.srv = &http.Server{Handler: p, ReadHeaderTimeout: 10 * time.Second}
	go p.srv.Serve(ln)

	mu.Lock()
	id := nextID
	nextID++
	instances[id] = p
	mu.Unlock()
	out, _ := json.Marshal(map[string]any{"handle": id, "port": ln.Addr().(*net.TCPAddr).Port, "token": p.token})
	return id, string(out), nil
}

//export NTStart
func NTStart(cfgJSON *C.char, fn C.nt_sign_fn, ctx unsafe.Pointer, out **C.char) C.int {
	t0 := time.Now()
	id, res, err := start(C.GoString(cfgJSON), fn, ctx)
	if err != nil {
		*out = C.CString(fmt.Sprintf(`{"error":%q}`, err.Error()))
		return -1
	}
	res = strings.TrimSuffix(res, "}") + fmt.Sprintf(`,"start_ms":%.3f}`, float64(time.Since(t0).Microseconds())/1000)
	*out = C.CString(res)
	return C.int(id)
}

//export NTStop
func NTStop(h C.int) {
	mu.Lock()
	p := instances[int(h)]
	delete(instances, int(h))
	mu.Unlock()
	if p != nil {
		p.srv.Close()
		p.tr.CloseIdleConnections()
	}
}

//export NTCloseIdle
func NTCloseIdle(h C.int) {
	mu.Lock()
	p := instances[int(h)]
	mu.Unlock()
	if p != nil {
		p.tr.CloseIdleConnections()
	}
}

// NTCheckCSR runs exactly the checks neptone-pki "sign" applies to a CSR
// (x509.ParseCertificateRequest, SignatureAlgorithm == MLDSA65, CheckSignature,
// ML-DSA-65 public key). Returns NULL on success or an error string.
//
//export NTCheckCSR
func NTCheckCSR(der *C.uchar, n C.int) *C.char {
	b := C.GoBytes(unsafe.Pointer(der), n)
	req, err := x509.ParseCertificateRequest(b)
	if err != nil {
		return C.CString("parse: " + err.Error())
	}
	if req.SignatureAlgorithm != x509.MLDSA65 {
		return C.CString("signature algorithm " + req.SignatureAlgorithm.String())
	}
	if err := req.CheckSignature(); err != nil {
		return C.CString("CheckSignature: " + err.Error())
	}
	if pub, ok := req.PublicKey.(*mldsa.PublicKey); !ok || pub.Parameters() != mldsa.MLDSA65() {
		return C.CString("public key is not ML-DSA-65")
	}
	return nil
}

//export NTVersion
func NTVersion() *C.char {
	return C.CString("neptonetls (" + goVersion() + ")")
}

//export NTFree
func NTFree(p *C.char) { C.free(unsafe.Pointer(p)) }
