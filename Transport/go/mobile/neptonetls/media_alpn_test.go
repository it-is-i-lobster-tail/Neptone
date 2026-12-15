package main

import (
	"crypto/tls"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"

	"neptone/internal/transport/tlstest"
)

func TestModuleHint(t *testing.T) {
	for want, paths := range map[string][]string{
		coreHint:       {"me", "search", "me/downloads", "me/downloads/1/files/2", "me/durable/progress", "music%2Ftracks", "bookshelf"},
		audiobooksHint: {"books", "tracks/id/audio", "me/progress", "books/id/representations"},
		musicHint:      {"artists", "albums", "genres", "music/tracks/id/representations", "me/playlists", "me/music-queue", "me/favourites", "me/ratings", "me/plays", "me/durable/playlists/id"},
		podcastsHint:   {"shows", "episodes/id/representations", "me/follows", "me/inbox", "me/episodes", "me/queue"},
	} {
		for _, path := range paths {
			if got := moduleHint("/v1/" + path); got != want {
				t.Errorf("%s: got %q, want %q", path, got, want)
			}
		}
	}
}

func TestProxyModuleALPN(t *testing.T) {
	lab := tlstest.NewLab(t, tlstest.Options{})
	// Observe offers without changing the HTTP/1.1-only TLS configuration
	// used by a legacy SQLite server.
	cfg := lab.Bundle(t).Main.Clone()
	var offers sync.Map
	cfg.GetConfigForClient = func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
		offers.Store(hello.Conn.RemoteAddr().String(), strings.Join(hello.SupportedProtos, ","))
		return nil, nil
	}
	ln, err := tls.Listen("tcp", "127.0.0.1:0", cfg)
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Values("X-Neptone-Download-Module") != nil {
			t.Error("leaked loopback download module")
		}
		cs := r.TLS
		if r.Host != addr || cs.ServerName != lab.Name || r.Header.Get("Authorization") != "" {
			t.Errorf("unexpected upstream host %q, SNI %q or leaked authorization", r.Host, cs.ServerName)
		}
		if cs.NegotiatedProtocol != "http/1.1" || cs.Version != tls.VersionTLS13 || cs.CurveID != tls.X25519MLKEM768 || cs.PeerCertificates[0].URIs[0].String() != "urn:neptone:device:test-phone" {
			t.Error("unexpected protocol or device identity")
		}
		offer, _ := offers.Load(r.RemoteAddr)
		w.Header().Set("Offer", fmt.Sprint(offer))
		w.Header().Set("Peer", r.RemoteAddr)
		fmt.Fprint(w, r.RequestURI)
	})}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close(); ln.Close() })
	key, chain, _ := device(t, lab)
	_, res := startProxy(t, lab, addr, key, chain)
	base := fmt.Sprintf("http://127.0.0.1:%d", res.Port)
	peers := map[string]string{}
	for _, tc := range []struct {
		path, offer string
		capability  bool
	}{
		{"/v1/me", "http/1.1", false},
		{"/v1/books", "neptone-audiobooks,http/1.1", false},
		{"/v1/artists", "neptone-music,http/1.1", false},
		{"/v1/shows", "neptone-podcasts,http/1.1", false},
		{"/v1/tracks/a%2Fb/audio", "neptone-audiobooks,http/1.1", true},
		{"/v1/music/tracks/abc/audio?profile=160", "neptone-music,http/1.1", true},
		{"/v1/episodes/abc/audio", "neptone-podcasts,http/1.1", true},
		{"/v1/me/downloads/a/files/b", "http/1.1", true},
	} {
		prefix, auth := base, "Bearer "+res.Token
		if tc.capability {
			prefix, auth = base+"/_t/"+res.Token, ""
		}
		r, body := get(t, prefix+tc.path, auth)
		if r.StatusCode != 200 || body != tc.path || r.Header.Get("Offer") != tc.offer {
			t.Fatalf("%s: got %d %q with offer %q, want %q", tc.path, r.StatusCode, body, r.Header.Get("Offer"), tc.offer)
		}
		peer := r.Header.Get("Peer")
		if prev, ok := peers[tc.offer]; ok && prev != peer {
			t.Errorf("%s: connection not reused: %s -> %s", tc.path, prev, peer)
		}
		peers[tc.offer] = peer
	}

	for _, tc := range []struct{ method, path, module, offer string }{
		{"POST", "/v1/me/downloads", "music", "neptone-music,http/1.1"},
		{"GET", "/v1/me/downloads/a?wait=25", "podcasts", "neptone-podcasts,http/1.1"},
		{"GET", "/v1/me/downloads/a/files/b", "audiobooks", "neptone-audiobooks,http/1.1"},
		{"POST", "/v1/me/downloads/a/confirm", "music", "neptone-music,http/1.1"},
		{"DELETE", "/v1/me/downloads/a", "podcasts", "neptone-podcasts,http/1.1"},
		{"GET", "/v1/me/downloads?limit=100", "music", "http/1.1"},
		{"GET", "/v1/me/downloads/a", "other", "http/1.1"},
		{"GET", "/v1/books", "music", "neptone-audiobooks,http/1.1"},
	} {
		req, err := http.NewRequest(tc.method, base+tc.path, nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer "+res.Token)
		req.Header.Set("X-Neptone-Download-Module", tc.module)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil || resp.StatusCode != 200 || string(body) != tc.path || resp.Header.Get("Offer") != tc.offer || resp.Header.Get("Peer") != peers[tc.offer] {
			t.Errorf("%s %s: expected reuse of %s pool, got %d %q %v (%v)", tc.method, tc.path, tc.offer, resp.StatusCode, body, resp.Header, err)
		}
	}
}
