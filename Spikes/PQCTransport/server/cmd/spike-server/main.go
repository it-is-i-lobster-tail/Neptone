// spike-server is a strict-profile HTTPS test server for the Neptone iOS
// transport spike. Its "strict" listener uses NeptoneD's internal/transport
// (copied verbatim) to build the tls.Config; the other listeners deliberately
// weaken one property so the iOS client can be shown to fail closed.
//
// Listeners (all on 127.0.0.1):
//
//	strict    ML-DSA-65 chain, X25519MLKEM768 only, mTLS required, NeptoneD policy
//	weak-kex  ML-DSA-65 chain, X25519 only (classical KEX), policy not enforced
//	weak-cert ECDSA P-256 chain (classical), X25519MLKEM768 only, policy not enforced
//	wrong-ca  ML-DSA-65 chain from an unrelated CA, NeptoneD policy
//	probe     ML-DSA-65 chain, Go default groups, client cert optional; logs only
//	classic   ECDSA P-256 chain, X25519 only, client cert optional (baseline that
//	          any stock TLS client accepts; the iOS client must refuse it)
//	enroll    plain HTTP, spike-only CSR -> neptone-pki sign bridge (+ media routes for ATS probes)
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"neptone/internal/transport"
)

var (
	certs    = flag.String("certs", "", "directory produced by run-spike.sh (server/, server-ca/, client-ca/)")
	media    = flag.String("media", "", "directory of audio fixtures")
	pkiBin   = flag.String("pki", "", "path to neptone-pki binary for /enroll")
	bind     = flag.String("bind", "127.0.0.1", "listen address (use the Mac's LAN IP for physical-device tests)")
	srvName  = flag.String("name", "localhost", "server DNS name (must match the server cert's DNS SAN)")
	basePort = flag.Int("port", 8440, "base port: enroll=base, strict=base+3, weak-kex=+4, weak-cert=+5, wrong-ca=+6, probe=+7")
)

var handshakes sync.Map // mode -> *atomic.Int64

func counter(mode string) *atomic.Int64 {
	v, _ := handshakes.LoadOrStore(mode, new(atomic.Int64))
	return v.(*atomic.Int64)
}

func schemeNames(s []tls.SignatureScheme) string {
	out := make([]string, len(s))
	for i, x := range s {
		out[i] = fmt.Sprintf("%v(0x%04x)", x, uint16(x))
	}
	return strings.Join(out, ",")
}

func curveNames(s []tls.CurveID) string {
	out := make([]string, len(s))
	for i, x := range s {
		out[i] = fmt.Sprintf("%v(0x%04x)", x, uint16(x))
	}
	return strings.Join(out, ",")
}

func versionNames(s []uint16) string {
	out := make([]string, len(s))
	for i, x := range s {
		out[i] = tls.VersionName(x)
	}
	return strings.Join(out, ",")
}

func describeCert(c *x509.Certificate) string {
	var ids []string
	for _, u := range c.URIs {
		ids = append(ids, u.String())
	}
	ids = append(ids, c.DNSNames...)
	return fmt.Sprintf("{subject=%q issuer=%q sigalg=%v pubkey=%T ids=%v ca=%v}", c.Subject.CommonName, c.Issuer.CommonName, c.SignatureAlgorithm, c.PublicKey, ids, c.IsCA)
}

// instrument wraps a config so every ClientHello and completed handshake is
// logged. If enforce is false the original VerifyConnection policy is not
// applied (used by the deliberately weak listeners, so that any refusal must
// come from the client).
func instrument(mode string, cfg *tls.Config, enforce bool, serverSig string) *tls.Config {
	c := cfg.Clone()
	orig := c.VerifyConnection
	c.GetConfigForClient = func(h *tls.ClientHelloInfo) (*tls.Config, error) {
		log.Printf("[%s] ClientHello from %s sni=%q versions=[%s] groups=[%s] sigalgs=[%s] alpn=%v", mode, h.Conn.RemoteAddr(), h.ServerName, versionNames(h.SupportedVersions), curveNames(h.SupportedCurves), schemeNames(h.SignatureSchemes), h.SupportedProtos)
		return nil, nil
	}
	c.VerifyConnection = func(cs tls.ConnectionState) error {
		var err error
		if enforce && orig != nil {
			err = orig(cs)
		}
		var chain []string
		for _, p := range cs.PeerCertificates {
			chain = append(chain, describeCert(p))
		}
		// Go does not expose the negotiated CertificateVerify scheme; it is
		// implied by the key type (an ML-DSA-65 key can only sign mldsa65).
		clientSig := "client_sig=none(no client cert)"
		if len(cs.PeerCertificates) > 0 {
			clientSig = fmt.Sprintf("client_sig=implied-by-key(%v)", cs.PeerCertificates[0].PublicKeyAlgorithm)
		}
		res := "ok"
		if err != nil {
			res = "POLICY-REJECT: " + err.Error()
		} else {
			counter(mode).Add(1)
		}
		log.Printf("[%s] handshake %s version=%s group=%v(0x%04x) cipher=%s alpn=%q resumed=%v server_sig=%s %s verified_chains=%d peer_chain=%v",
			mode, res, tls.VersionName(cs.Version), cs.CurveID, uint16(cs.CurveID), tls.CipherSuiteName(cs.CipherSuite), cs.NegotiatedProtocol, cs.DidResume, serverSig, clientSig, len(cs.VerifiedChains), chain)
		return err
	}
	return c
}

func readPEM(path string) []byte {
	b, err := os.ReadFile(path)
	if err != nil {
		log.Fatal(err)
	}
	return b
}

func ecdsaChain() tls.Certificate {
	caKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	now := time.Now()
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Spike classical ECDSA root"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(24 * time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	caDER, err := x509.CreateCertificate(rand.Reader, ca, ca, caKey.Public(), caKey)
	if err != nil {
		log.Fatal(err)
	}
	caCert, _ := x509.ParseCertificate(caDER)
	lk, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	leaf := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: *srvName}, DNSNames: []string{*srvName}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(24 * time.Hour), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, leaf, caCert, lk.Public(), caKey)
	if err != nil {
		log.Fatal(err)
	}
	// Export the classical root so tests can (deliberately) trust it.
	if *certs != "" {
		_ = os.WriteFile(filepath.Join(*certs, "weak-ecdsa-ca.pem"), pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}), 0644)
	}
	return tls.Certificate{Certificate: [][]byte{der, caDER}, PrivateKey: lk}
}

// pattern is a deterministic, seekable byte stream used for large-download
// tests: byte i is derived from splitmix64(i/8 ^ version-salt).
type pattern struct {
	size, off int64
	salt      uint64
	drop      int64 // if >0, a transfer that crosses this absolute offset fails there (simulated connection loss)
	hitDrop   bool
}

func splitmix(x uint64) uint64 {
	x += 0x9e3779b97f4a7c15
	x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9
	x = (x ^ (x >> 27)) * 0x94d049bb133111eb
	return x ^ (x >> 31)
}

func (p *pattern) Read(b []byte) (int, error) {
	if p.off >= p.size {
		return 0, io.EOF
	}
	if p.hitDrop {
		return 0, errors.New("simulated connection loss")
	}
	n := int64(len(b))
	if p.drop > 0 && p.off < p.drop && n >= p.drop-p.off {
		n = p.drop - p.off
		p.hitDrop = true
	}
	if n > p.size-p.off {
		n = p.size - p.off
	}
	var w [8]byte
	for i := int64(0); i < n; {
		pos := p.off + i
		binary.LittleEndian.PutUint64(w[:], splitmix(uint64(pos/8)^p.salt))
		k := copy(b[i:n], w[pos%8:])
		i += int64(k)
	}
	p.off += n
	return int(n), nil
}

func (p *pattern) Seek(off int64, whence int) (int64, error) {
	switch whence {
	case io.SeekStart:
		p.off = off
	case io.SeekCurrent:
		p.off += off
	case io.SeekEnd:
		p.off = p.size + off
	}
	if p.off < 0 {
		return 0, errors.New("negative seek")
	}
	return p.off, nil
}

var shaCache sync.Map

func mux(mode string) http.Handler {
	m := http.NewServeMux()
	m.HandleFunc("GET /api/hello", func(w http.ResponseWriter, r *http.Request) {
		dev := ""
		if r.TLS != nil && len(r.TLS.PeerCertificates) > 0 && len(r.TLS.PeerCertificates[0].URIs) == 1 {
			dev = r.TLS.PeerCertificates[0].URIs[0].String()
		}
		out := map[string]any{"ok": true, "mode": mode, "device": dev, "time": time.Now().UTC().Format(time.RFC3339Nano)}
		if r.TLS != nil {
			out["tls"] = map[string]any{"version": tls.VersionName(r.TLS.Version), "group": r.TLS.CurveID.String(), "cipher": tls.CipherSuiteName(r.TLS.CipherSuite), "alpn": r.TLS.NegotiatedProtocol}
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(out)
	})
	m.HandleFunc("GET /debug/handshakes", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "%d", counter(mode).Load())
	})
	m.HandleFunc("GET /media/{name}", func(w http.ResponseWriter, r *http.Request) {
		name := filepath.Base(r.PathValue("name"))
		f, err := os.Open(filepath.Join(*media, name))
		if err != nil {
			http.NotFound(w, r)
			return
		}
		defer f.Close()
		st, _ := f.Stat()
		w.Header().Set("ETag", fmt.Sprintf("\"%x-%x\"", st.Size(), st.ModTime().UnixNano()))
		w.Header().Set("Accept-Ranges", "bytes")
		ct := map[string]string{".m4a": "audio/mp4", ".mp4": "audio/mp4", ".mp3": "audio/mpeg", ".ogg": "audio/ogg", ".opus": "audio/ogg", ".caf": "audio/x-caf", ".flac": "audio/flac"}[filepath.Ext(name)]
		if ct != "" {
			w.Header().Set("Content-Type", ct)
		}
		log.Printf("[%s] GET %s range=%q if-range=%q", mode, r.URL.Path, r.Header.Get("Range"), r.Header.Get("If-Range"))
		http.ServeContent(w, r, name, st.ModTime(), f)
	})
	m.HandleFunc("GET /large/{size}", func(w http.ResponseWriter, r *http.Request) {
		size, err := strconv.ParseInt(r.PathValue("size"), 10, 64)
		if err != nil || size <= 0 || size > 4<<30 {
			http.Error(w, "bad size", 400)
			return
		}
		v, _ := strconv.ParseUint(r.URL.Query().Get("v"), 10, 64)
		drop, _ := strconv.ParseInt(r.URL.Query().Get("drop"), 10, 64)
		w.Header().Set("ETag", fmt.Sprintf("\"large-%d-v%d\"", size, v))
		w.Header().Set("Content-Type", "application/octet-stream")
		log.Printf("[%s] GET %s v=%d range=%q if-range=%q", mode, r.URL.Path, v, r.Header.Get("Range"), r.Header.Get("If-Range"))
		if drop > 0 {
			log.Printf("[%s] will drop the connection at byte %d", mode, drop)
		}
		http.ServeContent(w, r, "", time.Unix(1700000000, 0), &pattern{size: size, salt: v * 0x1000193, drop: drop})
	})
	m.HandleFunc("GET /large/{size}/sha256", func(w http.ResponseWriter, r *http.Request) {
		size, _ := strconv.ParseInt(r.PathValue("size"), 10, 64)
		v, _ := strconv.ParseUint(r.URL.Query().Get("v"), 10, 64)
		key := fmt.Sprintf("%d/%d", size, v)
		if s, ok := shaCache.Load(key); ok {
			io.WriteString(w, s.(string))
			return
		}
		h := sha256.New()
		io.Copy(h, &pattern{size: size, salt: v * 0x1000193})
		s := hex.EncodeToString(h.Sum(nil))
		shaCache.Store(key, s)
		io.WriteString(w, s)
	})
	return m
}

// enroll is a spike-only bridge: it checks the CSR with Go's x509 exactly like
// neptone-pki does, then runs the real neptone-pki "sign" command. In
// production the CSR travels over an independently authenticated channel.
func enroll(w http.ResponseWriter, r *http.Request) {
	name := r.URL.Query().Get("name")
	body, err := io.ReadAll(io.LimitReader(r.Body, 65536))
	if err != nil {
		http.Error(w, err.Error(), 400)
		return
	}
	der := body
	if p, _ := pem.Decode(body); p != nil {
		der = p.Bytes
	}
	req, err := x509.ParseCertificateRequest(der)
	if err != nil {
		log.Printf("[enroll] ParseCertificateRequest FAILED: %v", err)
		http.Error(w, "parse: "+err.Error(), 400)
		return
	}
	if err := req.CheckSignature(); err != nil {
		log.Printf("[enroll] CheckSignature FAILED: %v", err)
		http.Error(w, "signature: "+err.Error(), 400)
		return
	}
	log.Printf("[enroll] CSR ok: sigalg=%v pubkey=%T uris=%v", req.SignatureAlgorithm, req.PublicKey, req.URIs)
	dir, _ := os.MkdirTemp("", "enroll")
	defer os.RemoveAll(dir)
	csrPath := filepath.Join(dir, "request.pem")
	_ = os.WriteFile(csrPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE REQUEST", Bytes: der}), 0600)
	out := filepath.Join(dir, "cert.pem")
	hours := r.URL.Query().Get("hours")
	if hours == "" {
		hours = "24"
	}
	cmd := exec.Command(*pkiBin, "sign", "-role", "client", "-name", name, "-ca", filepath.Join(*certs, "client-ca"), "-csr", csrPath, "-out", out, "-hours", hours)
	res, err := cmd.CombinedOutput()
	log.Printf("[enroll] neptone-pki sign -name %s -> err=%v output=%q", name, err, strings.TrimSpace(string(res)))
	if err != nil {
		http.Error(w, "neptone-pki: "+string(res), 400)
		return
	}
	w.Header().Set("Content-Type", "application/x-pem-file")
	w.Write(readPEM(out))
}

func serve(mode string, port int, cfg *tls.Config) {
	srv := &http.Server{
		Addr:              fmt.Sprintf("127.0.0.1:%d", port),
		Handler:           mux(mode),
		TLSConfig:         cfg,
		TLSNextProto:      map[string]func(*http.Server, *tls.Conn, http.Handler){}, // HTTP/1.1 only
		ErrorLog:          log.New(os.Stderr, "["+mode+"] ", log.LstdFlags|log.Lmicroseconds),
		ReadHeaderTimeout: 10 * time.Second,
	}
	log.Printf("[%s] listening on https://%s:%d (bound %s)", mode, *srvName, port, *bind)
	log.Fatal(srv.ListenAndServeTLS("", ""))
}

func main() {
	flag.Parse()
	log.SetFlags(log.LstdFlags | log.Lmicroseconds)
	log.SetOutput(os.Stderr)
	sd := filepath.Join(*certs, "server")
	scert, skey := filepath.Join(sd, "cert.pem"), filepath.Join(sd, "key.pem")
	sroot, croot := filepath.Join(*certs, "server-ca", "ca.pem"), filepath.Join(*certs, "client-ca", "ca.pem")

	// strict: NeptoneD's transport.Load, unchanged.
	strict, err := transport.Load(scert, skey, sroot, croot, *srvName, true)
	if err != nil {
		log.Fatalf("transport.Load: %v", err)
	}

	weakKex := strict.Clone()
	weakKex.CurvePreferences = []tls.CurveID{tls.X25519}

	ec := ecdsaChain()
	weakCert := &tls.Config{MinVersion: tls.VersionTLS13, MaxVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{tls.X25519MLKEM768}, Certificates: []tls.Certificate{ec}, SessionTicketsDisabled: true, NextProtos: []string{"http/1.1"}, ClientAuth: tls.RequestClientCert}
	classic := &tls.Config{MinVersion: tls.VersionTLS12, CurvePreferences: []tls.CurveID{tls.X25519}, Certificates: []tls.Certificate{ec}, NextProtos: []string{"http/1.1"}, ClientAuth: tls.RequestClientCert}

	other, err := transport.Fixture(*srvName, true)
	if err != nil {
		log.Fatal(err)
	}
	otherCert, err := tls.X509KeyPair(other.Cert, other.Key)
	if err != nil {
		log.Fatal(err)
	}
	wrongCA := transport.Config(otherCert, strict.ClientCAs, *srvName, true)

	probe := strict.Clone()
	probe.CurvePreferences = nil
	probe.ClientAuth = tls.RequestClientCert

	go func() {
		// Plain HTTP on loopback (spike-only): /enroll plus the same media
		// routes, used to probe ATS behaviour for http://127.0.0.1 in an app.
		m := http.NewServeMux()
		m.HandleFunc("POST /enroll", enroll)
		m.Handle("/", mux("plain"))
		addr := fmt.Sprintf("%s:%d", *bind, *basePort)
		log.Printf("[enroll] listening on http://%s (spike-only)", addr)
		log.Fatal(http.ListenAndServe(addr, m))
	}()
	go serve("weak-kex", *basePort+4, instrument("weak-kex", weakKex, false, "mldsa65"))
	go serve("weak-cert", *basePort+5, instrument("weak-cert", weakCert, false, "ecdsa_secp256r1_sha256"))
	go serve("wrong-ca", *basePort+6, instrument("wrong-ca", wrongCA, true, "mldsa65"))
	go serve("probe", *basePort+7, instrument("probe", probe, false, "mldsa65"))
	go serve("classic", *basePort+8, instrument("classic", classic, false, "ecdsa_secp256r1_sha256"))
	serve("strict", *basePort+3, instrument("strict", strict, true, "mldsa65"))
}
