#!/bin/bash
# Re-records the NeptoneD responses the mapper tests decode (NeptoneTests/Fixtures/NeptoneD).
#
# Start a synthetic stack from a NeptoneD checkout first, e.g.
#   NEPTONE_API_PORT=28443 NEPTONE_COMPOSE_PROJECT=neptone-fixtures NEPTONE_DEV_OUT=$PWD/.dev \
#     make dev FIXTURE_SET=synthetic
# then: API/capture-fixtures.sh <dev-out-dir> <neptone-player binary> [host:port]
# The script writes progress, a favourite, a playlist and a download on the test-a device,
# so run it once on a fresh stack (a second run records 412s for the progress writes).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dev=${1:?dev output directory (contains devices/test-a)}
player=${2:?path to a built neptone-player}
endpoint=${3:-127.0.0.1:28443}
out="$(cd "$(dirname "$0")/.." && pwd)/NeptoneTests/Fixtures/NeptoneD"
mkdir -p "$out"
cd "$out"
np() { "$player" -tls "$dev/devices/test-a" -name localhost -endpoint "$endpoint" "$@"; }
first() { python3 -c "import json,sys;d=json.load(open('$1'));print($2)"; }

np get /v1/me > me.json
np get "/v1/sync?limit=500" > sync-snapshot.json
np get /v1/books > books.json
# The multi-file book: its detail, a position in it and its download.
multi=$(first books.json "[b['id'] for b in d['books'] if b.get('track_count', 0) > 1][0]")
np get "/v1/books/$multi" > book-detail.json
np get /v1/shows > shows.json
show=$(first shows.json "d['shows'][0]['id']")
np get "/v1/shows/$show" > show-detail.json
np get "/v1/shows/$show/episodes" > show-episodes.json
np get "/v1/episodes/$(first show-episodes.json "d['episodes'][0]['id']")" > episode.json
np get /v1/artists > artists.json
np get /v1/albums > albums.json
np get "/v1/albums/$(first albums.json "d['albums'][0]['id']")" > album-detail.json
np get /v1/music/tracks > music-tracks.json
np get /v1/me/home > home.json
np get "/v1/search?q=Duet" > search.json
np get /v1/me/queue > episode-queue.json
np get /v1/me/music-queue > music-queue.json

read -r t1 t2 < <(first music-tracks.json "' '.join(t['id'] for t in d['tracks'][:2])")
echo "{\"name\":\"Fixture Mix\",\"track_ids\":[\"$t1\",\"$t2\"]}" | np -idempotency-key "$(uuidgen | tr A-F a-f)" post /v1/me/playlists > playlist-created.json 2>/dev/null
read -r book track rev < <(first book-detail.json "d['id'],d['tracks'][0]['id'],d['tracks'][0]['media_revision']" | tr -d "(),'")
echo "{\"track_id\":\"$track\",\"position_ms\":1500,\"media_revision\":\"$rev\",\"completed\":false}" | np -create put "/v1/me/progress/$book" > book-progress.json 2>/dev/null
echo "{\"track_id\":\"$track\",\"position_ms\":2000,\"media_revision\":\"$rev\",\"completed\":false}" | np -create put "/v1/me/progress/$book" 2>/dev/null | head -1 > problem-precondition.json || true
read -r episode edition < <(first episode.json "d['id'],d['edition_id']" | tr -d "(),'")
echo "{\"edition_id\":\"$edition\",\"position_ms\":1200,\"completed\":false}" | np -create put "/v1/me/episodes/$episode/progress" > episode-progress.json 2>/dev/null
np put "/v1/me/favourites/music_track/$t1" </dev/null >/dev/null 2>&1
np get /v1/me/continue > continue.json
np get /v1/me/favourites > favourites.json
np get /v1/me/playlists > playlists.json
np get "/v1/sync?cursor=$(first sync-snapshot.json "d['next_cursor']")" > sync-incremental.json
np get /v1/books/00000000000000000000000000000000 2>/dev/null | head -1 > problem-not-found.json || true
np get "/v1/sync?cursor=AAAA" 2>/dev/null | head -1 > problem-sync-cursor.json || true
# Representations and a transcoded multi-file download (Two Part Book at 32 kbps).
np get "/v1/music/tracks/$t1/representations" > representations-track.json
np get "/v1/episodes/$episode/representations" > representations-episode.json
np get "/v1/books/$book/representations" > representations-book.json
echo "{\"items\":[{\"kind\":\"book\",\"id\":\"$multi\",\"profile\":\"32\"}]}" | np -idempotency-key "$(uuidgen | tr A-F a-f)" post /v1/me/downloads > download-created.json 2>/dev/null
download=$(first download-created.json "d['downloads'][0]['id']")
for _ in $(seq 1 30); do
    np get "/v1/me/downloads/$download?wait=5" > download-ready.json 2>/dev/null
    [ "$(first download-ready.json "d['state']")" = ready ] && break
done
for _ in 1 2 3; do np get /v1/me/downloads > downloads.json 2>/dev/null && [ -s downloads.json ] && break; done
read -r file sha < <(first download-ready.json "d['files'][0]['file_id'],d['files'][0]['sha256']" | tr -d "(),'")
echo "{\"files\":[{\"file_id\":\"$file\",\"sha256\":\"$sha\"}]}" | np -idempotency-key "$(uuidgen | tr A-F a-f)" post "/v1/me/downloads/$download/confirm" > download-confirmed.json 2>/dev/null
echo "{\"files\":[{\"file_id\":\"$file\",\"sha256\":\"$(printf '0%.0s' {1..64})\"}]}" | np -idempotency-key "$(uuidgen | tr A-F a-f)" post "/v1/me/downloads/$download/confirm" 2>/dev/null | head -1 > problem-confirm-mismatch.json || true
python3 -I "$here/make-unknown-fixtures.py" "$out"
echo "Recorded $(ls | wc -l | tr -d ' ') fixtures in $out"
