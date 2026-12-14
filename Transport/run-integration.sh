#!/usr/bin/env bash
# Runs the app against a real, disposable NeptoneD on loopback ports 28440-28449, from the
# iOS Simulator: the transport and enrollment suites, the app's whole live stack (enroll ->
# /v1/me -> sync -> stream the original and a transcoded profile -> download with confirm ->
# offline playback -> revoke), and the sign-in screen with pasted QR text.
#
#   Transport/run-integration.sh                 build everything, run the integration suite
#   NEPTONED_DIR=... Transport/run-integration.sh   use another NeptoneD checkout (read only)
#   NEPTONE_SIMULATOR=<udid|name> ...            simulator to test on
#   KEEP=1 ...                                   leave the server running until Ctrl-C
#
# The NeptoneD checkout is only read: binaries go to a scratch directory. The server is
# configured with three roots (server, listener, operator), an online issuing intermediate
# under the listener root, the strict main listener and the enrollment listener (the first
# free ports in 28440-28449). neptone-testbed adds a plain-HTTP control endpoint for operator
# actions (the next free port) and six enrollment listeners that break one trust rule each
# (ephemeral loopback ports).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
neptoned="${NEPTONED_DIR:-$HOME/repos/NeptoneD/.worktrees/integration}"
simulator="${NEPTONE_SIMULATOR:-Neptone • iPhone 13 mini}"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/go/bin:$HOME/go/bin"
export GOTOOLCHAIN=go1.27.5 GOWORK=off GOFLAGS=-buildvcs=false
umask 077

for tool in go ffmpeg ffprobe python3 xcodebuild; do
  command -v "$tool" >/dev/null || { echo "run-integration: $tool is required" >&2; exit 1; }
done
# Main listener, enrollment listener and testbed control: the first free ports in 28440-28449.
free=()
for port in $(seq 28440 28449); do
  nc -z 127.0.0.1 "$port" 2>/dev/null || free+=("$port")
done
(( ${#free[@]} >= 3 )) || { echo "run-integration: need 3 free ports in 28440-28449" >&2; exit 1; }
api_port=${free[0]} enroll_port=${free[1]} control_port=${free[2]}
control="http://127.0.0.1:$control_port"

d="$(mktemp -d "${TMPDIR:-/tmp}/neptone-integration.XXXXXX")"
d="$(cd "$d" && pwd -P)" # the scanner refuses library paths through symlinks (/var, /tmp)
pids=()
cleanup() {
  for pid in "${pids[@]:-}"; do [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$d"
}
trap cleanup EXIT
log() { printf '\n== %s\n' "$*"; }

log "build NeptoneD from $neptoned @ $(git -C "$neptoned" rev-parse --short HEAD) into scratch"
mkdir -p "$d"/{bin,state,backup,exchange,scratch,media,tls,transcode}
for app in api indexer pki player; do
  go build -C "$neptoned" -o "$d/bin/$app" "./cmd/neptone-$app"
done
go build -C "$here/go" -o "$d/bin/testbed" ./cmd/neptone-testbed
pki="$d/bin/pki"

log "verify media routing between the iOS transport and this NeptoneD edge"
NEPTONE_TEST_EDGE_BINARY="$d/bin/api" go test -C "$here/go" -count=1 -run '^TestNeptoneDEdge$' ./mobile/neptonetls

log "three roots, issuing intermediate, server certificate for localhost"
"$pki" ca -role server -dir "$d/server-ca" >/dev/null
"$pki" ca -role listener -dir "$d/listener-ca" >/dev/null
"$pki" ca -role operator -dir "$d/operator-ca" >/dev/null
"$pki" intermediate -ca "$d/listener-ca" -dir "$d/issuing" -days 180 >/dev/null
"$pki" csr -role server -name localhost -dir "$d/server" >/dev/null
"$pki" sign -role server -name localhost -ca "$d/server-ca" -csr "$d/server/request.pem" -out "$d/tls/cert.pem" >/dev/null
cp "$d/server/key.pem" "$d/tls/key.pem"
cp "$d/server-ca/ca.pem" "$d/tls/server-ca.pem"
cp "$d/listener-ca/ca.pem" "$d/tls/listener-ca.pem"
cp "$d/operator-ca/ca.pem" "$d/tls/operator-ca.pem"
cp "$d/issuing/issuing-key.pem" "$d/tls/issuing-key.pem"
cp "$d/issuing/issuing-ca.pem" "$d/tls/issuing-ca.pem"
"$pki" csr -role operator -name urn:neptone:operator:integration -dir "$d/operator" >"$d/operator.fp"
"$pki" sign -role operator -name urn:neptone:operator:integration -ca "$d/operator-ca" -csr "$d/operator/request.pem" -out "$d/operator/cert.pem" >/dev/null
cp "$d/tls/server-ca.pem" "$d/operator/server-ca.pem"
cp "$d/operator-ca/ca.pem" "$d/operator/client-ca.pem"

log "configure (transcoding on), bootstrap the operator, index a two-track fixture book"
python3 - "$d" "$api_port" "$enroll_port" "$(command -v ffmpeg)" "$(command -v ffprobe)" <<'PY'
import json, os, pathlib, sys
d = pathlib.Path(sys.argv[1])
ffmpeg, ffprobe = (os.path.realpath(p) for p in sys.argv[4:6])
api, enroll = f"127.0.0.1:{sys.argv[2]}", f"127.0.0.1:{sys.argv[3]}"
fp = (d / "operator.fp").read_text().strip()
(d / "bootstrap.json").write_text(json.dumps({"uri": "urn:neptone:operator:integration", "fingerprint": fp, "account_id": "operator", "role": "operator"}))
cfg = {
    "listen": api, "server_name": "localhost",
    "state_dir": str(d / "state"), "backup_dir": str(d / "backup"), "exchange_dir": str(d / "exchange"),
    "tls_dir": str(d / "tls"), "scratch_dir": str(d / "scratch"), "libraries": {"demo": str(d / "media")},
    "backup_interval_seconds": 3600, "ffmpeg": ffmpeg,
    "transcode": {"cache_dir": str(d / "transcode"), "cache_max_bytes": 1 << 30, "ffmpeg": ffmpeg, "ffprobe": ffprobe,
                  "workers": 2, "live_streams": 4},
    "enrollment": {"listen": enroll, "enroll_address": enroll, "api_address": api,
                   "per_ip_per_minute": 600, "ip_failure_limit": 1000},
}
(d / "config").write_text(json.dumps(cfg))
cfg["bootstrap_file"] = str(d / "bootstrap.json")
(d / "init-config").write_text(json.dumps(cfg))
PY
NEPTONE_CONFIG="$d/init-config" "$d/bin/api" init >/dev/null
printf 'demo\n' >"$d/media/.neptone-library"
mkdir "$d/media/Fixture Book"
# 60 s tracks, long enough to seek a live transcode. 96 kbps AAC offers the 64/32 profiles.
ffmpeg -nostdin -v error -f lavfi -i 'sine=frequency=440:duration=60' -metadata title="Fixture Book" -metadata track=1 -c:a aac -b:a 96k "$d/media/Fixture Book/01.m4a"
ffmpeg -nostdin -v error -f lavfi -i 'sine=frequency=220:duration=60' -metadata title="Fixture Book" -metadata track=2 -c:a libmp3lame -b:a 128k "$d/media/Fixture Book/02.mp3"
# A one-track book: server-prepared downloads take single-file items.
mkdir "$d/media/Single Book"
ffmpeg -nostdin -v error -f lavfi -i 'sine=frequency=330:duration=30' -metadata title="Single Book" -metadata track=1 -c:a aac -b:a 96k "$d/media/Single Book/01.m4a"
NEPTONE_CONFIG="$d/config" "$d/bin/indexer" -ffprobe "$(command -v ffprobe)" -ffmpeg "$(command -v ffmpeg)" 2>"$d/indexer.log" || { cat "$d/indexer.log" >&2; exit 1; }

log "start neptone-api on $api_port (enrollment $enroll_port)"
NEPTONE_CONFIG="$d/config" "$d/bin/api" serve >"$d/server.log" 2>&1 &
pids+=($!)
for _ in $(seq 1 60); do
  NEPTONE_CONFIG="$d/config" "$d/bin/api" probe readiness >/dev/null 2>&1 && break
  kill -0 "${pids[0]}" 2>/dev/null || { cat "$d/server.log" >&2; exit 1; }
  sleep 0.25
done
NEPTONE_CONFIG="$d/config" "$d/bin/api" probe readiness >/dev/null
ctl() { "$d/bin/player" -tls "$d/operator" -name localhost -endpoint "127.0.0.1:$api_port" "$@"; }
printf '{"display_name":"Integration","id":"listener"}\n' | ctl post /v1/admin/accounts >/dev/null
printf '{"libraries":["demo"]}\n' | ctl put /v1/admin/accounts/listener/grants >/dev/null

log "start neptone-testbed"
"$d/bin/testbed" -server-ca "$d/tls/server-ca.pem" -player "$d/bin/player" -operator-tls "$d/operator" \
  -api "127.0.0.1:$api_port" -control "127.0.0.1:$control_port" -account listener 2>"$d/testbed.log" &
pids+=($!)
for _ in $(seq 1 40); do curl -sf "$control/weak" >/dev/null && break; sleep 0.25; done
if [[ "${KEEP:-0}" == 1 ]]; then
  # Only interactive local sessions need a printable invitation.
  curl -sf -X POST "$control/enrollments?label=manual" | python3 -c 'import json,sys; print("enrollment text:", json.load(sys.stdin)["qr_payload"])'
  echo "server running (logs in $d); Ctrl-C to stop"
  wait
fi

log "build and run the integration suite on $simulator"
cd "$root"
"$here/build-xcframework.sh"
destination="platform=iOS Simulator,name=$simulator"
[[ "$simulator" =~ ^[0-9A-F-]{36}$ ]] && destination="id=$simulator"
set +e
TEST_RUNNER_NEPTONE_TESTBED="$control" xcodebuild test \
  -project Neptone.xcodeproj -scheme Neptone -destination "$destination" \
  -derivedDataPath "$root/.derivedData" \
  -only-testing:NeptoneTests/TransportIntegrationTests \
  -only-testing:NeptoneTests/LiveStackIntegrationTests \
  -only-testing:NeptoneUITests/LiveSignInUITests 2>&1 | tee "$d/xcodebuild.log" | grep -E '^(integration:|✔|✘|◇ Test run)|Test Case .*(passed|failed)|error:'
status=${PIPESTATUS[0]}
set -e
if [[ $status != 0 ]]; then
  echo "--- server log (tail)"; tail -40 "$d/server.log"
  echo "--- testbed log"; cat "$d/testbed.log"
  exit "$status"
fi
grep -q transcode_self_test_failed "$d/server.log" && { echo "--- transcoder self-test failed:"; grep transcode_self_test "$d/server.log"; }
echo "PASS: enrollment, /v1/me, range reads, AVPlayer, renewal, copied-key conflict, revocation, weak-server refusals;"
echo "      live stack: sync, original + transcoded (live, ?t= seek, cached ranges), download with confirm, offline playback, revoke; live sign-in UI"
