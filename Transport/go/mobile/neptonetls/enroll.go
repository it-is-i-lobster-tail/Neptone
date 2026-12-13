package main

import (
	"bytes"
	"context"
	"crypto/mldsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"sync"
	"syscall"
	"time"

	"neptone/internal/transport"
)

// enrollRequest is the input of NTEnroll. The QR payload has already been parsed
// strictly by the app (trust order step 1) and the CSR built and signed by the
// device key (step 2); this performs steps 3–5.
type enrollRequest struct {
	ServerName     string `json:"server_name"`
	EnrollAddress  string `json:"enroll_address"`
	APIAddress     string `json:"api_address"`
	ServerCASHA256 string `json:"server_ca_sha256"` // base64url, no padding (QR "ca")
	Code           string `json:"code"`
	ExpiresAt      int64  `json:"expires_at"`
	CSRPEM         string `json:"csr_pem"`
	PublicKey      string `json:"public_key"` // base64 raw ML-DSA-65 public key of the CSR's key
	Connect        string `json:"connect,omitempty"`
	TimeoutMillis  int    `json:"timeout_ms,omitempty"`
}

// redeemResponse mirrors POST /v1/enrollments/redeem; unknown members are refused.
type redeemResponse struct {
	DeviceID            string `json:"device_id"`
	AccountID           string `json:"account_id"`
	DeviceURI           string `json:"device_uri"`
	CertificateChainPEM string `json:"certificate_chain_pem"`
	ServerCAPEM         string `json:"server_ca_pem"`
	APIAddress          string `json:"api_address"`
	ServerName          string `json:"server_name"`
	NotAfter            int64  `json:"not_after"`
}

type enrollResult struct {
	Status   int            `json:"status"` // 201 first issue, 200 replay
	Response redeemResponse `json:"response"`
	// RootPEM is the root validated during the handshake (step 3), re-encoded.
	RootPEM string `json:"root_pem"`
}

// failure is the error envelope every export returns.
type failure struct {
	Kind      string `json:"kind"` // invalid_input, network, tls, untrusted_server, http, verify
	Message   string `json:"message"`
	Status    int    `json:"status,omitempty"`
	Code      string `json:"code,omitempty"`
	RequestID string `json:"request_id,omitempty"`
}

func (f *failure) Error() string { return f.Kind + ": " + f.Message }

func fail(kind, msg string) *failure { return &failure{Kind: kind, Message: msg} }

const redeemPath = "/v1/enrollments/redeem"

func enroll(ctx context.Context, rq enrollRequest, now func() time.Time) (*enrollResult, *failure) {
	if rq.ExpiresAt <= now().Unix() {
		return nil, fail("invalid_input", "enrollment code expired")
	}
	pinBytes, err := base64.RawURLEncoding.DecodeString(rq.ServerCASHA256)
	if err != nil || len(pinBytes) != sha256.Size {
		return nil, fail("invalid_input", "server_ca_sha256 must be 32 bytes of unpadded base64url")
	}
	var pin [32]byte
	copy(pin[:], pinBytes)
	pubRaw, err := base64.StdEncoding.DecodeString(rq.PublicKey)
	if err != nil {
		return nil, fail("invalid_input", "public_key is not base64")
	}
	pub, err := newPublicKey(pubRaw)
	if err != nil {
		return nil, fail("invalid_input", err.Error())
	}
	if rq.ServerName == "" || rq.EnrollAddress == "" || rq.APIAddress == "" || rq.Code == "" || rq.CSRPEM == "" {
		return nil, fail("invalid_input", "missing field")
	}
	timeout := 20 * time.Second
	if rq.TimeoutMillis > 0 {
		timeout = time.Duration(rq.TimeoutMillis) * time.Millisecond
	}
	body, _ := json.Marshal(map[string]string{"code": rq.Code, "csr_pem": rq.CSRPEM})

	// Step 3: strict profile, no client certificate, SNI = server_name, and the
	// complete pinned verification (verbatim NeptoneD VerifyPinnedChain) inside
	// the handshake, so nothing is written before it succeeds.
	var mu sync.Mutex
	var pinned *x509.Certificate
	var pinErr error
	cfg := transport.PinnedEnrollClientConfig(rq.ServerName, pin, func(c *x509.Certificate) { mu.Lock(); pinned = c; mu.Unlock() })
	verify := cfg.VerifyConnection
	cfg.VerifyConnection = func(cs tls.ConnectionState) error {
		err := verify(cs)
		if err != nil {
			mu.Lock()
			pinErr = err
			mu.Unlock()
		}
		return err
	}
	cfg.SessionTicketsDisabled = true
	cfg.ClientSessionCache = nil
	cfg.Certificates = nil
	cfg.GetClientCertificate = nil
	// The spec asks the client to offer only mldsa65 (0x0905). crypto/tls has no
	// client-side knob for the offered signature_algorithms, so Go offers its
	// default list. The pinned verification rejects any non-ML-DSA-65 certificate,
	// and CertificateVerify must be made by the (ML-DSA-65) leaf key, so the
	// server can only authenticate with mldsa65.

	var tlsStage, handshakeDone bool
	dialer := &net.Dialer{Timeout: timeout}
	tr := &http.Transport{
		DisableKeepAlives: true, ForceAttemptHTTP2: false, Proxy: nil, DisableCompression: true,
		DialTLSContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if rq.Connect != "" {
				addr = rq.Connect
			}
			raw, err := dialer.DialContext(ctx, network, addr)
			if err != nil {
				return nil, err
			}
			mu.Lock()
			tlsStage = true
			mu.Unlock()
			c := tls.Client(raw, cfg)
			if err := c.HandshakeContext(ctx); err != nil {
				raw.Close()
				return nil, err
			}
			mu.Lock()
			handshakeDone = true
			mu.Unlock()
			return c, nil
		},
	}
	defer tr.CloseIdleConnections()
	cl := &http.Client{Transport: tr, Timeout: timeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	hr, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://"+rq.EnrollAddress+redeemPath, bytes.NewReader(body))
	if err != nil {
		return nil, fail("invalid_input", "enroll_address: "+err.Error())
	}
	hr.Host = rq.EnrollAddress
	hr.Header.Set("Content-Type", "application/json")
	hr.Header.Set("Accept", "application/json")
	res, err := cl.Do(hr)
	if err != nil {
		mu.Lock()
		pe, stage, done := pinErr, tlsStage, handshakeDone
		mu.Unlock()
		switch {
		case pe != nil:
			return nil, fail("untrusted_server", pe.Error())
		case done:
			// The request may have reached the server and the response been lost:
			// retrying with the same key and code is safe (200 replay).
			return nil, fail("network", "connection lost after the handshake: "+err.Error())
		case stage && closedByPeer(err):
			// Closed without a TLS alert: NeptoneD drops connections over its per-source
			// budget before the handshake. Nothing was sent; retrying later is safe.
			return nil, fail("network", "connection closed during the handshake: "+err.Error())
		case stage:
			return nil, fail("tls", err.Error())
		default:
			return nil, fail("network", err.Error())
		}
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, 64<<10))
	if err != nil {
		return nil, fail("network", err.Error())
	}
	if res.StatusCode != http.StatusOK && res.StatusCode != http.StatusCreated {
		var p struct {
			Code      string `json:"code"`
			RequestID string `json:"request_id"`
		}
		_ = json.Unmarshal(raw, &p)
		if p.RequestID == "" {
			p.RequestID = res.Header.Get("X-Request-ID")
		}
		return nil, &failure{Kind: "http", Message: res.Status, Status: res.StatusCode, Code: p.Code, RequestID: p.RequestID}
	}
	mu.Lock()
	root := pinned
	mu.Unlock()
	if root == nil {
		return nil, fail("untrusted_server", "no pinned root after handshake")
	}
	var out redeemResponse
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if err := d.Decode(&out); err != nil {
		return nil, fail("verify", "redeem response: "+err.Error())
	}
	if d.More() {
		return nil, fail("verify", "redeem response: trailing data")
	}
	if err := verifyRedeemResponse(rq, pub, root, out, now()); err != nil {
		return nil, fail("verify", err.Error())
	}
	return &enrollResult{Status: res.StatusCode, Response: out, RootPEM: pemOf([]*x509.Certificate{root})}, nil
}

// verifyRedeemResponse is trust-order step 5.
func verifyRedeemResponse(rq enrollRequest, pub *mldsa.PublicKey, root *x509.Certificate, out redeemResponse, now time.Time) error {
	var pin [32]byte
	b, _ := base64.RawURLEncoding.DecodeString(rq.ServerCASHA256)
	copy(pin[:], b)
	r, err := parsePinnedRoot(out.ServerCAPEM, &pin)
	if err != nil {
		return errors.New("redeem response: server_ca_pem: " + err.Error())
	}
	if !bytes.Equal(r.Raw, root.Raw) {
		return errors.New("redeem response: server_ca_pem is not the root validated during the handshake")
	}
	if out.ServerName != rq.ServerName || out.APIAddress != rq.APIAddress {
		return errors.New("redeem response: server_name or api_address differs from the enrollment code")
	}
	if out.DeviceID == "" || out.AccountID == "" {
		return errors.New("redeem response: missing device_id or account_id")
	}
	if _, err := verifyIssuedChain(out.CertificateChainPEM, pub, out.DeviceURI, out.NotAfter, now); err != nil {
		return errors.New("redeem response: " + err.Error())
	}
	return nil
}

// closedByPeer reports a connection the server closed or reset without a TLS alert.
func closedByPeer(err error) bool {
	return errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE)
}
