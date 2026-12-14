package main

import (
	"net/http"
	"strings"
)

const (
	coreHint       = ""
	audiobooksHint = "neptone-audiobooks"
	musicHint      = "neptone-music"
	podcastsHint   = "neptone-podcasts"
)

// Classify the escaped path after removing the local capability prefix.
// Representations belong to their media resource. Shared download jobs
// and files under /v1/me/downloads stay on the core API.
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
	return tr[moduleHint(r.URL.EscapedPath())].RoundTrip(r)
}

func (tr moduleTransports) CloseIdleConnections() {
	for _, pool := range tr {
		pool.CloseIdleConnections()
	}
}
