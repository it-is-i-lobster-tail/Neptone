package main

import (
	"net"
	"strings"
)

// Zero keeps the original API listener. Only the app can configure ports,
// never a header, query parameter, or capability URL supplied by a caller.
type mediaPorts struct {
	Audiobooks uint16 `json:"audiobooks"`
	Music      uint16 `json:"music"`
	Podcasts   uint16 `json:"podcasts"`
}

func (ports mediaPorts) port(path string) uint16 {
	path, ok := strings.CutPrefix(path, "/v1/")
	if !ok {
		return 0
	}
	resource, rest, _ := strings.Cut(path, "/")
	switch resource {
	case "books", "tracks":
		return ports.Audiobooks
	case "artists", "albums", "genres", "music":
		return ports.Music
	case "shows", "episodes":
		return ports.Podcasts
	case "me":
		sub, tail, _ := strings.Cut(rest, "/")
		switch sub {
		case "progress":
			return ports.Audiobooks
		case "playlists", "music-queue", "favourites", "ratings", "plays":
			return ports.Music
		case "durable":
			if name, _, _ := strings.Cut(tail, "/"); name == "playlists" {
				return ports.Music
			}
		case "follows", "inbox", "episodes", "queue":
			return ports.Podcasts
		}
	}
	return 0
}

func (ports mediaPorts) address(apiAddress, path string) string {
	port := ports.port(path)
	if port == 0 {
		return apiAddress
	}
	host, _, err := net.SplitHostPort(apiAddress)
	if err != nil {
		return apiAddress
	}
	return net.JoinHostPort(host, itoa(int(port)))
}
