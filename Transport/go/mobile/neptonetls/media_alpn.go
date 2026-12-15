package main

import (
	"net/http"
	"strings"
)

const (
	downloadModuleHeader = "X-Neptone-Download-Module"
	coreHint             = ""
	audiobooksHint       = "neptone-audiobooks"
	musicHint            = "neptone-music"
	podcastsHint         = "neptone-podcasts"
)

// Classify the escaped path after removing the local capability prefix.
// Downloads without a local module hint use the general API.
func moduleHint(path string) string {
	path, ok := strings.CutPrefix(path, "/v1/")
	if !ok {
		return coreHint
	}
	resource, rest, _ := strings.Cut(path, "/")
	switch resource {
	case "books", "tracks":
		return audiobooksHint
	case "artists", "albums", "genres", "music":
		return musicHint
	case "shows", "episodes":
		return podcastsHint
	case "me":
		sub, tail, _ := strings.Cut(rest, "/")
		switch sub {
		case "progress":
			return audiobooksHint
		case "playlists", "music-queue", "favourites", "ratings", "plays":
			return musicHint
		case "durable":
			if name, _, _ := strings.Cut(tail, "/"); name == "playlists" {
				return musicHint
			}
		case "follows", "inbox", "episodes", "queue":
			return podcastsHint
		}
	}
	return coreHint
}

// The listener selects a backend once per TLS connection. A single pool
// keyed by host would reuse that connection across unrelated modules.
type moduleTransports map[string]*http.Transport

func (tr moduleTransports) RoundTrip(r *http.Request) (*http.Response, error) {
	path := r.URL.EscapedPath()
	hint := moduleHint(path)
	// Download IDs are opaque. Accept only known local hints on the shared
	// download routes, and never send the loopback header upstream.
	if values := r.Header.Values(downloadModuleHeader); len(values) > 0 {
		r = r.Clone(r.Context())
		r.Header.Del(downloadModuleHeader)
		if len(values) == 1 && ((path == "/v1/me/downloads" && r.Method == http.MethodPost) || strings.HasPrefix(path, "/v1/me/downloads/")) {
			switch values[0] {
			case "music":
				hint = musicHint
			case "audiobooks":
				hint = audiobooksHint
			case "podcasts":
				hint = podcastsHint
			}
		}
	}
	return tr[hint].RoundTrip(r)
}

func (tr moduleTransports) CloseIdleConnections() {
	for _, pool := range tr {
		pool.CloseIdleConnections()
	}
}
