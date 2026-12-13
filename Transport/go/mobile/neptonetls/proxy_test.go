package main

import (
	"crypto/mldsa"
	"crypto/tls"
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"neptone/internal/transport/tlstest"
)

type mainServer struct {
	lab  *tlstest.Lab
	addr string
}

func newMainServer(t *testing.T, lab *tlstest.Lab, cfg *tls.Config) *mainServer {
	t.Helper()
	ln, err := tls.Listen("tcp", "127.0.0.1:0", cfg)
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		uri := r.TLS.PeerCertificates[0].URIs[0].String()
		fmt.Fprintf(w, `{"path":%q,"raw":%q,"device":%q,"group":%q}`, r.URL.Path, r.URL.EscapedPath(), uri, r.TLS.CurveID)
	})}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })
	return &mainServer{lab: lab, addr: ln.Addr().String()}
}

func device(t *testing.T, lab *tlstest.Lab) (*mldsa.PrivateKey, string, int64) {
	t.Helper()
	k, _ := mldsa.GenerateKey(mldsa.MLDSA65())
	chain, leaf, err := lab.Bundle(t).Issuer.IssueDevice(k.PublicKey(), "urn:neptone:device:test-phone", 2*time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	return k, string(chain), leaf.NotAfter.Unix()
}

func startProxy(t *testing.T, lab *tlstest.Lab, addr string, k *mldsa.PrivateKey, chain string) (*proxy, *startResult) {
	t.Helper()
	sc := startConfig{APIAddress: addr, ServerName: lab.Name, RootPEM: string(tlstest.PEM(lab.ServerRoot)), ChainPEM: chain,
		DeviceURI: "urn:neptone:device:test-phone", PublicKey: base64.StdEncoding.EncodeToString(k.PublicKey().Bytes())}
	signer := &swiftSigner{goSign: func(m []byte) ([]byte, error) { return k.Sign(nil, m, &mldsa.Options{}) }}
	p, res, f := startWith(sc, signer, time.Now())
	if f != nil {
		t.Fatal(f)
	}
	t.Cleanup(p.close)
	return p, res
}

func get(t *testing.T, url string, header string) (*http.Response, string) {
	t.Helper()
	r, _ := http.NewRequest("GET", url, nil)
	if header != "" {
		r.Header.Set("Authorization", header)
	}
	res, err := http.DefaultClient.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return res, string(b)
}

func TestProxyStrictMTLS(t *testing.T) {
	lab := tlstest.NewLab(t, tlstest.Options{})
	srv := newMainServer(t, lab, lab.Bundle(t).Main)
	k, chain, _ := device(t, lab)
	p, res := startProxy(t, lab, srv.addr, k, chain)
	base := fmt.Sprintf("http://127.0.0.1:%d", res.Port)

	r, body := get(t, base+"/v1/me", "Bearer "+res.Token)
	if r.StatusCode != 200 || !strings.Contains(body, "urn:neptone:device:test-phone") || !strings.Contains(body, "X25519MLKEM768") {
		t.Fatalf("%d %s", r.StatusCode, body)
	}
	if d := r.Header.Get("X-Neptone-Server-Date"); d == "" || d != r.Header.Get("Date") {
		t.Fatalf("server date %q, Date %q", d, r.Header.Get("Date"))
	}
	if r, body = get(t, base+"/_t/"+res.Token+"/v1/x", ""); r.StatusCode != 200 || !strings.Contains(body, `"/v1/x"`) {
		t.Fatalf("capability URL: %d %s", r.StatusCode, body)
	}
	if r, body = get(t, base+"/_t/"+res.Token+"/v1/episodes/a%2Fb/audio", ""); r.StatusCode != 200 || !strings.Contains(body, `"raw":"/v1/episodes/a%2Fb/audio"`) {
		t.Fatalf("escaped capability URL: %d %s", r.StatusCode, body)
	}
	if r, body = get(t, base+"/v1/episodes/a%2Fb/audio", "Bearer "+res.Token); r.StatusCode != 200 || !strings.Contains(body, `"raw":"/v1/episodes/a%2Fb/audio"`) {
		t.Fatalf("escaped path: %d %s", r.StatusCode, body)
	}
	if r, _ = get(t, base+"/v1/me", "Bearer wrong"); r.StatusCode != 403 {
		t.Fatalf("wrong token: %d", r.StatusCode)
	}
	if r, _ = get(t, base+"/elsewhere", "Bearer "+res.Token); r.StatusCode != 404 {
		t.Fatalf("non-/v1 path: %d", r.StatusCode)
	}
	if p.signer.count.Load() < 1 {
		t.Fatal("device key never signed")
	}
}

func TestProxyFailsClosed(t *testing.T) {
	lab := tlstest.NewLab(t, tlstest.Options{})
	k, chain, _ := device(t, lab)
	t.Run("server from another root", func(t *testing.T) {
		other := tlstest.NewLab(t, tlstest.Options{})
		srv := newMainServer(t, other, other.Bundle(t).Main)
		_, res := startProxy(t, lab, srv.addr, k, chain)
		r, _ := get(t, fmt.Sprintf("http://127.0.0.1:%d/v1/me", res.Port), "Bearer "+res.Token)
		if r.StatusCode != 502 || r.Header.Get("X-Neptone-Transport-Error-Kind") != "tls" || r.Header.Get("X-Neptone-Transport-Error") == "" {
			t.Fatalf("%d %v", r.StatusCode, r.Header)
		}
	})
	t.Run("classical key exchange", func(t *testing.T) {
		cfg := lab.Bundle(t).Main.Clone()
		cfg.CurvePreferences = []tls.CurveID{tls.X25519}
		cfg.VerifyConnection = nil
		srv := newMainServer(t, lab, cfg)
		_, res := startProxy(t, lab, srv.addr, k, chain)
		r, _ := get(t, fmt.Sprintf("http://127.0.0.1:%d/v1/me", res.Port), "Bearer "+res.Token)
		if r.StatusCode != 502 || r.Header.Get("X-Neptone-Transport-Error-Kind") != "tls" {
			t.Fatalf("%d %v", r.StatusCode, r.Header)
		}
	})
	t.Run("server says the device certificate expired", func(t *testing.T) {
		// NeptoneD verifies the client chain in the handshake; an expired leaf gets the
		// certificate_expired alert. Run the server's clock past the leaf's notAfter.
		cfg := lab.Bundle(t).Main.Clone()
		cfg.Time = func() time.Time { return time.Now().Add(5 * 365 * 24 * time.Hour) }
		srv := newMainServer(t, lab, cfg)
		_, res := startProxy(t, lab, srv.addr, k, chain)
		r, _ := get(t, fmt.Sprintf("http://127.0.0.1:%d/v1/me", res.Port), "Bearer "+res.Token)
		if r.StatusCode != 502 || r.Header.Get("X-Neptone-Transport-Error-Kind") != "credential_expired" {
			t.Fatalf("%d %v", r.StatusCode, r.Header)
		}
	})
	t.Run("unreachable", func(t *testing.T) {
		_, res := startProxy(t, lab, "127.0.0.1:1", k, chain)
		r, _ := get(t, fmt.Sprintf("http://127.0.0.1:%d/v1/me", res.Port), "Bearer "+res.Token)
		if r.StatusCode != 502 || r.Header.Get("X-Neptone-Transport-Error-Kind") != "network" {
			t.Fatalf("%d %v", r.StatusCode, r.Header)
		}
	})
	t.Run("credential for another key", func(t *testing.T) {
		other, _ := mldsa.GenerateKey(mldsa.MLDSA65())
		sc := startConfig{APIAddress: "127.0.0.1:1", ServerName: lab.Name, RootPEM: string(tlstest.PEM(lab.ServerRoot)), ChainPEM: chain,
			DeviceURI: "urn:neptone:device:test-phone", PublicKey: base64.StdEncoding.EncodeToString(other.PublicKey().Bytes())}
		if _, _, f := startWith(sc, &swiftSigner{}, time.Now()); f == nil || f.Kind != "invalid_input" {
			t.Fatalf("got %+v", f)
		}
	})
	t.Run("expired credential", func(t *testing.T) {
		sc := startConfig{APIAddress: "127.0.0.1:1", ServerName: lab.Name, RootPEM: string(tlstest.PEM(lab.ServerRoot)), ChainPEM: chain,
			DeviceURI: "urn:neptone:device:test-phone", PublicKey: base64.StdEncoding.EncodeToString(k.PublicKey().Bytes())}
		if _, _, f := startWith(sc, &swiftSigner{}, time.Now().Add(3*time.Hour)); f == nil || f.Kind != "credential_expired" {
			t.Fatalf("got %+v", f)
		}
	})
}

func TestProxyKeepsPreferredPortAndToken(t *testing.T) {
	lab := tlstest.NewLab(t, tlstest.Options{})
	k, chain, _ := device(t, lab)
	p1, r1 := startProxy(t, lab, "127.0.0.1:1", k, chain)
	p1.close()
	sc := startConfig{APIAddress: "127.0.0.1:1", ServerName: lab.Name, RootPEM: string(tlstest.PEM(lab.ServerRoot)), ChainPEM: chain,
		DeviceURI: "urn:neptone:device:test-phone", PublicKey: base64.StdEncoding.EncodeToString(k.PublicKey().Bytes()),
		Port: r1.Port, Token: strings.Repeat("ab", 32)}
	p2, r2, f := startWith(sc, &swiftSigner{}, time.Now())
	if f != nil {
		t.Fatal(f)
	}
	defer p2.close()
	if r2.Port != r1.Port || r2.Token != strings.Repeat("ab", 32) {
		t.Fatalf("port %d->%d token %s", r1.Port, r2.Port, r2.Token)
	}
}

func TestVerifyIssuedRenewal(t *testing.T) {
	lab := tlstest.NewLab(t, tlstest.Options{})
	k, chain, notAfter := device(t, lab)
	root := string(tlstest.PEM(lab.ServerRoot))
	ok := verifyIssuedRequest{ChainPEM: chain, ServerCAPEM: root, PinnedRootPEM: root,
		PublicKey: base64.StdEncoding.EncodeToString(k.PublicKey().Bytes()), DeviceURI: "urn:neptone:device:test-phone", NotAfter: notAfter}
	if f := verifyIssued(ok, time.Now()); f != nil {
		t.Fatal(f)
	}
	other := tlstest.NewLab(t, tlstest.Options{})
	bads := map[string]func(r *verifyIssuedRequest){
		"other root": func(r *verifyIssuedRequest) { r.ServerCAPEM = string(tlstest.PEM(other.ServerRoot)) },
		"wrong uri":  func(r *verifyIssuedRequest) { r.DeviceURI = "urn:neptone:device:x" },
		"not_after":  func(r *verifyIssuedRequest) { r.NotAfter++ },
		"old key": func(r *verifyIssuedRequest) {
			o, _ := mldsa.GenerateKey(mldsa.MLDSA65())
			r.PublicKey = base64.StdEncoding.EncodeToString(o.PublicKey().Bytes())
		},
	}
	for name, mut := range bads {
		r := ok
		mut(&r)
		if f := verifyIssued(r, time.Now()); f == nil || f.Kind != "verify" {
			t.Fatalf("%s: got %+v", name, f)
		}
	}
}
