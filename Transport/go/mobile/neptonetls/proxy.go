package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
	"unsafe"

	"neptone/internal/transport"
)

// startConfig is the input of NTStart.
type startConfig struct {
	APIAddress string `json:"api_address"`       // host:port of the main listener
	ServerName string `json:"server_name"`       // DNS SAN required in the server certificate (SNI)
	RootPEM    string `json:"root_pem"`          // the pinned server root (exactly one)
	ChainPEM   string `json:"chain_pem"`         // device leaf + issuing intermediate
	DeviceURI  string `json:"device_uri"`        // urn:neptone:device:<label>
	PublicKey  string `json:"public_key"`        // base64 raw ML-DSA-65 public key of the signer
	Connect    string `json:"connect,omitempty"` // dial override (tests); SNI and Host stay server_name
	Port       int    `json:"port,omitempty"`    // preferred loopback port (keeps capability URLs stable)
	Token      string `json:"token,omitempty"`   // 64 hex; per-launch secret chosen by the app
}

type startResult struct {
	Handle   int    `json:"handle"`
	Port     int    `json:"port"`
	Token    string `json:"token"`
	NotAfter int64  `json:"not_after"`
}

type stats struct {
	mu                sync.Mutex
	Handshakes        int       `json:"handshakes"`
	HandshakeFailures int       `json:"handshake_failures"`
	HandshakeMillis   []float64 `json:"handshake_ms"`
	LastVersion       string    `json:"last_version"`
	LastGroup         string    `json:"last_group"`
	LastError         string    `json:"last_error"`
	Signatures        int64     `json:"signatures"`
}

type proxy struct {
	token  string
	dialTo string
	signer *swiftSigner
	ln     net.Listener
	srv    *http.Server
	tr     moduleTransports
	rp     *httputil.ReverseProxy
	st     stats
}

var tokenPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

type kindError struct {
	kind string
	err  error
}

func (e *kindError) Error() string { return e.err.Error() }
func (e *kindError) Unwrap() error { return e.err }

func (p *proxy) dialTLS(ctx context.Context, network, addr string, cfg *tls.Config) (net.Conn, error) {
	if p.dialTo != "" {
		addr = p.dialTo
	}
	d := net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	raw, err := d.DialContext(ctx, network, addr)
	if err != nil {
		return nil, &kindError{"network", err}
	}
	start := time.Now()
	tc := tls.Client(raw, cfg)
	err = tc.HandshakeContext(ctx)
	ms := float64(time.Since(start).Microseconds()) / 1000
	p.st.mu.Lock()
	defer p.st.mu.Unlock()
	if err != nil {
		p.st.HandshakeFailures++
		p.st.LastError = err.Error()
		raw.Close()
		if closedByPeer(err) {
			return nil, &kindError{"network", err} // dropped before a TLS alert (connection budget)
		}
		return nil, &kindError{"tls", err}
	}
	cs := tc.ConnectionState()
	p.st.Handshakes++
	p.st.HandshakeMillis = append(p.st.HandshakeMillis, ms)
	if len(p.st.HandshakeMillis) > 50 {
		p.st.HandshakeMillis = p.st.HandshakeMillis[1:]
	}
	p.st.LastVersion = tls.VersionName(cs.Version)
	p.st.LastGroup = cs.CurveID.String()
	return tc, nil
}

func (p *proxy) authorized(r *http.Request) bool {
	prefix := "/_t/" + p.token + "/"
	if len(r.URL.Path) >= len(prefix) && subtle.ConstantTimeCompare([]byte(r.URL.Path[:len(prefix)]), []byte(prefix)) == 1 {
		// Keep the rest of the path exactly as escaped (IDs may contain %2F).
		escaped := r.URL.EscapedPath()
		r.URL.Path = r.URL.Path[len(prefix)-1:]
		r.URL.RawPath = ""
		if strings.HasPrefix(escaped, prefix) {
			r.URL.RawPath = escaped[len(prefix)-1:]
		}
		return true
	}
	return subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+p.token)) == 1
}

func (p *proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if !p.authorized(r) {
		w.Header().Set("X-Neptone-Transport-Error", "loopback token refused")
		w.Header().Set("X-Neptone-Transport-Error-Kind", "loopback")
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	r.Header.Del("Authorization")
	switch r.URL.Path {
	case "/_neptone/health":
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"ok":true}`))
		return
	case "/_neptone/stats":
		p.st.mu.Lock()
		p.st.Signatures = p.signer.count.Load()
		b, _ := json.Marshal(&p.st)
		p.st.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		w.Write(b)
		return
	}
	if !strings.HasPrefix(r.URL.Path, "/v1/") {
		w.Header().Set("X-Neptone-Transport-Error", "only /v1/ paths are forwarded")
		w.Header().Set("X-Neptone-Transport-Error-Kind", "loopback")
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	p.rp.ServeHTTP(w, r)
}

func headerSafe(s string) string {
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return ' '
		}
		return r
	}, s)
	if len(s) > 512 {
		s = s[:512]
	}
	return s
}

func start(sc startConfig, fn signFn, ctx unsafe.Pointer, now time.Time) (*proxy, *startResult, *failure) {
	return startWith(sc, &swiftSigner{fn: fn, ctx: ctx}, now)
}

func startWith(sc startConfig, signer *swiftSigner, now time.Time) (*proxy, *startResult, *failure) {
	if sc.APIAddress == "" || sc.ServerName == "" {
		return nil, nil, fail("invalid_input", "api_address and server_name are required")
	}
	root, err := parsePinnedRoot(sc.RootPEM, nil)
	if err != nil {
		return nil, nil, fail("invalid_input", err.Error())
	}
	pubRaw, err := base64.StdEncoding.DecodeString(sc.PublicKey)
	if err != nil {
		return nil, nil, fail("invalid_input", "public_key is not base64")
	}
	pub, err := newPublicKey(pubRaw)
	if err != nil {
		return nil, nil, fail("invalid_input", err.Error())
	}
	chain, err := parsePEMCerts(sc.ChainPEM)
	if err != nil || len(chain) != 2 {
		return nil, nil, fail("invalid_input", "chain_pem must be leaf and issuing intermediate")
	}
	if !now.Before(chain[0].NotAfter) {
		return nil, nil, fail("credential_expired", "device certificate expired")
	}
	if _, err := verifyIssuedChain(sc.ChainPEM, pub, sc.DeviceURI, 0, now); err != nil {
		return nil, nil, fail("invalid_input", err.Error())
	}
	signer.pub = pub
	cert := tls.Certificate{Certificate: [][]byte{chain[0].Raw, chain[1].Raw}, PrivateKey: signer, Leaf: chain[0]}
	roots := x509.NewCertPool()
	roots.AddCert(root)
	// NeptoneD's client policy, verbatim: TLS 1.3 only, X25519MLKEM768 only,
	// ML-DSA-65 own certificate, no tickets, http/1.1, and VerifyConnection
	// requiring an all-ML-DSA-65 server chain to the pinned root with the
	// serverAuth EKU and a DNS SAN equal to server_name.
	cfg := transport.StrictClientConfig(&cert, roots, sc.ServerName)

	token := sc.Token
	if token == "" {
		b := make([]byte, 32)
		if _, err := rand.Read(b); err != nil {
			return nil, nil, fail("internal", err.Error())
		}
		token = hex.EncodeToString(b)
	} else if !tokenPattern.MatchString(token) {
		return nil, nil, fail("invalid_input", "token must be 64 lowercase hex characters")
	}
	p := &proxy{token: token, tr: make(moduleTransports), dialTo: sc.Connect, signer: signer}
	for _, hint := range []string{coreHint, audiobooksHint, musicHint, podcastsHint} {
		client := cfg.Clone()
		if hint != coreHint {
			// The first offer is a routing hint. Even legacy single-server
			// deployments can still negotiate the actual protocol, HTTP/1.1.
			client.NextProtos = append([]string{hint}, cfg.NextProtos...)
		}
		p.tr[hint] = &http.Transport{
			DialTLSContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
				return p.dialTLS(ctx, network, addr, client)
			},
			ForceAttemptHTTP2:     false,
			MaxIdleConnsPerHost:   6,
			IdleConnTimeout:       60 * time.Second,
			ResponseHeaderTimeout: 30 * time.Second,
			DisableCompression:    true,
			Proxy:                 nil,
		}
	}
	up := &url.URL{Scheme: "https", Host: sc.APIAddress}
	p.rp = &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(up)
			pr.Out.Host = sc.APIAddress
		},
		Transport:     p.tr,
		FlushInterval: -1,
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			kind := "network"
			var ke *kindError
			if isExpiredAlert(err) {
				// NeptoneD rejects an expired device leaf in the handshake. With TLS 1.3 the
				// alert can arrive after the client's handshake finished, on the first read.
				kind = "credential_expired"
			} else if errors.As(err, &ke) {
				kind = ke.kind
			} else if errors.Is(err, context.Canceled) {
				kind = "cancelled"
			}
			w.Header().Set("X-Neptone-Transport-Error", headerSafe(err.Error()))
			w.Header().Set("X-Neptone-Transport-Error-Kind", kind)
			http.Error(w, "upstream unavailable", http.StatusBadGateway)
		},
	}
	var ln net.Listener
	if sc.Port > 0 && sc.Port < 65536 {
		ln, _ = net.Listen("tcp", net.JoinHostPort("127.0.0.1", itoa(sc.Port)))
	}
	if ln == nil {
		ln, err = net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			return nil, nil, fail("internal", "loopback listen: "+err.Error())
		}
	}
	p.ln = ln
	p.srv = &http.Server{Handler: p, ReadHeaderTimeout: 10 * time.Second, MaxHeaderBytes: 64 << 10}
	go p.srv.Serve(ln)
	return p, &startResult{Port: ln.Addr().(*net.TCPAddr).Port, Token: token, NotAfter: chain[0].NotAfter.Unix()}, nil
}

func (p *proxy) close() {
	p.srv.Close()
	// A fast restart can precede Serve registering its listener with srv.
	p.ln.Close()
	p.tr.CloseIdleConnections()
}

func itoa(i int) string {
	b, _ := json.Marshal(i)
	return string(b)
}

// isExpiredAlert reports whether the server sent the TLS certificate_expired alert (45).
// crypto/tls surfaces received alerts as a net.OpError "remote error" wrapping an unexported
// alert type, so the alert's text is the only stable signal.
func isExpiredAlert(err error) bool {
	return err != nil && strings.Contains(err.Error(), "tls: expired certificate")
}
