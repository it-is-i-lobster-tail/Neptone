package main

import (
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"neptone/internal/transport/tlstest"
)

// Run against a locally built NeptoneD. This checks both sides of the
// routing convention together, including connection reuse by the iOS proxy.
func TestNeptoneDEdge(t *testing.T) {
	bin := os.Getenv("NEPTONE_TEST_EDGE_BINARY")
	if bin == "" {
		t.Skip("set NEPTONE_TEST_EDGE_BINARY to the local neptone-api binary")
	}
	lab := tlstest.NewLab(t, tlstest.Options{})
	cfg := lab.Bundle(t).Main
	upstream := func(label string) string {
		ln, err := tls.Listen("tcp", "127.0.0.1:0", cfg.Clone())
		if err != nil {
			t.Fatal(err)
		}
		srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.TLS.PeerCertificates[0].URIs[0].String() != "urn:neptone:device:test-phone" || r.TLS.CurveID != tls.X25519MLKEM768 || r.TLS.Version != tls.VersionTLS13 {
				t.Error("device or TLS profile mismatch")
			}
			if r.Header.Get(downloadModuleHeader) != "" {
				t.Error("loopback-only header reached backend")
			}
			fmt.Fprint(w, label)
		})}
		go srv.Serve(ln)
		t.Cleanup(func() { srv.Close(); ln.Close() })
		return ln.Addr().String()
	}
	core := upstream("core")
	pools := "audiobooks=" + upstream("audiobooks") + ",music=" + upstream("music") + ",podcasts=" + upstream("podcasts")
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	ln.Close()
	cmd := exec.CommandContext(t.Context(), bin, "route")
	cmd.Env = append(os.Environ(), "NEPTONE_EDGE_LISTEN="+addr, "NEPTONE_CORE_UPSTREAM="+core, "NEPTONE_MEDIA_UPSTREAMS="+pools, "NEPTONE_MEDIA_HYBRID=false")
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
	deadline := time.Now().Add(5 * time.Second)
	for {
		c, err := net.DialTimeout("tcp", addr, 100*time.Millisecond)
		if err == nil {
			c.Close()
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("edge did not start")
		}
		time.Sleep(25 * time.Millisecond)
	}
	key, chain, _ := device(t, lab)
	_, res := startProxy(t, lab, addr, key, chain)
	base := fmt.Sprintf("http://127.0.0.1:%d", res.Port)
	for _, op := range []struct{ path, want string }{
		{"/me", "core"}, {"/books", "audiobooks"}, {"/music/tracks", "music"}, {"/shows", "podcasts"},
		{"/tracks/id/audio", "audiobooks"}, {"/episodes/id/audio", "podcasts"}, {"/music/tracks/id/audio", "music"}, {"/sync", "core"},
	} {
		prefix, auth := base, "Bearer "+res.Token
		if strings.HasSuffix(op.path, "/audio") {
			prefix += "/_t/" + res.Token
			auth = ""
		}
		response, body := get(t, prefix+"/v1"+op.path, auth)
		if response.StatusCode != 200 || body != op.want {
			t.Fatalf("%s: status %d, backend %q, want %s", op.path, response.StatusCode, body, op.want)
		}
	}

	// The same opaque URL must reach different workers across requests to
	// the same proxy. A missing hint still reaches the general listener.
	for _, name := range []string{"music", "podcasts", "audiobooks", "core", "music"} {
		req, err := http.NewRequestWithContext(t.Context(), "GET", base+"/v1/me/downloads/job/files/file", nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer "+res.Token)
		req.Header.Set("Range", "bytes=0-3")
		if name != "core" {
			req.Header.Set(downloadModuleHeader, name)
		}
		response, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		data, err := io.ReadAll(response.Body)
		response.Body.Close()
		if err != nil || response.StatusCode != 200 || string(data) != name {
			t.Fatalf("download via %s: HTTP %d, %q (%v)", name, response.StatusCode, data, err)
		}
	}
}
