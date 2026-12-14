package main

import (
	"fmt"
	"net"
	"strconv"
	"strings"
	"testing"

	"neptone/internal/transport/tlstest"
)

func TestMediaPorts(t *testing.T) {
	ports := mediaPorts{8451, 8452, 8453}
	for want, resources := range map[uint16][]string{
		8451: {"books", "tracks", "me/progress"},
		8452: {"artists", "albums", "genres", "music", "me/playlists", "me/durable/playlists", "me/music-queue", "me/favourites", "me/ratings", "me/plays"},
		8453: {"shows", "episodes", "me/follows", "me/inbox", "me/episodes", "me/queue"},
		0:    {"me", "me/certificate", "admin", "downloads", "me/downloads", "me/bookmarks", "me/durable/playlists-extra", "music%2Ftracks", "bookshelf", "me/queues"},
	} {
		for _, resource := range resources {
			for _, suffix := range []string{"", "/abc"} {
				path := "/v1/" + resource + suffix
				if got := ports.port(path); got != want {
					t.Errorf("%s got %d, want %d", path, got, want)
				}
			}
		}
	}
	if addr := ports.address("[::1]:8443", "/v1/books"); addr != "[::1]:8451" {
		t.Fatal(addr)
	}
}

func TestMediaPortProxy(t *testing.T) {
	lab := tlstest.NewLab(t, tlstest.Options{})
	main := newMainServer(t, lab, lab.Bundle(t).Main)
	media := newMainServer(t, lab, lab.Bundle(t).Main)
	k, chain, _ := device(t, lab)
	p, res := startProxy(t, lab, main.addr, k, chain)
	base := fmt.Sprintf("http://127.0.0.1:%d", res.Port)
	check := func(path, token, address string) {
		t.Helper()
		r, body := get(t, base+path, token)
		if r.StatusCode != 200 || !strings.Contains(body, `"listener":"`+address+`"`) || !strings.Contains(body, "urn:neptone:device:test-phone") {
			t.Fatalf("%s got %d %s, want listener %s", path, r.StatusCode, body, address)
		}
	}
	bearer := "Bearer " + res.Token
	check("/v1/episodes", bearer, main.addr)
	_, value, _ := net.SplitHostPort(media.addr)
	port, _ := strconv.Atoi(value)
	p.ports.Store(&mediaPorts{Podcasts: uint16(port)})
	check("/v1/episodes", bearer, media.addr)
	check("/_t/"+res.Token+"/v1/episodes/a%2Fb/audio?profile=original", "", media.addr)
	check("/v1/books", bearer, main.addr)
	check("/v1/me", bearer, main.addr)
	// A dedicated listener must match the same pin, even when the main
	// listener is available and already has a warm connection.
	other := tlstest.NewLab(t, tlstest.Options{})
	untrusted := newMainServer(t, other, other.Bundle(t).Main)
	_, value, _ = net.SplitHostPort(untrusted.addr)
	port, _ = strconv.Atoi(value)
	p.ports.Store(&mediaPorts{Podcasts: uint16(port)})
	if r, _ := get(t, base+"/v1/episodes", bearer); r.StatusCode != 502 || r.Header.Get("X-Neptone-Transport-Error-Kind") != "tls" {
		t.Fatalf("untrusted media listener: %d %v", r.StatusCode, r.Header)
	}
	p.ports.Store(&mediaPorts{})
	check("/v1/episodes", bearer, main.addr)
}
