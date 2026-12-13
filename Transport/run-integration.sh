#!/usr/bin/env bash
# Runs the app's transport and enrollment against a real, disposable NeptoneD on loopback
# ports 28440-28449, from the iOS Simulator.
#
#   Transport/run-integration.sh                 build everything, run the integration suite
#   NEPTONED_DIR=... Transport/run-integration.sh   use another NeptoneD checkout (read only)
#   NEPTONE_SIMULATOR=<udid|name> ...            simulator to test on
#   KEEP=1 ...                                   leave the server running until Ctrl-C
#
# The NeptoneD checkout is only read: binaries go to a scratch directory. The server is
# configured with three roots (server, listener, operator), an online issuing intermediate
# under the listener root, the strict main listener on 28440 and the enrollment listener on
# 28441. neptone-testbed adds six enrollment listeners that break one trust rule each
# (28442-28447) and a plain-HTTP control endpoint on 28449 for operator actions.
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
for port in 28440 28441 28442 28443 28444 28445 28446 28447 28449; do
  if nc -z 127.0.0.1 "$port" 2>/dev/null; then echo "run-integration: port $port is in use" >&2; exit 1; fi
done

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
mkdir -p "$d"/{bin,state,backup,exchange,scratch,media,tls}
for app in api indexer pki player; do
  go build -C "$neptoned" -o "$d/bin/$app" "./cmd/neptone-$app"
done
go build -C "$here/go" -o "$d/bin/testbed" ./cmd/neptone-testbed
pki="$d/bin/pki"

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

log "configure, bootstrap the operator, index a two-track fixture book"
python3 - "$d" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
fp = (d / "operator.fp").read_text().strip()
(d / "bootstrap.json").write_text(json.dumps({"uri": "urn:neptone:operator:integration", "fingerprint": fp, "account_id": "operator", "role": "operator"}))
cfg = {
    "listen": "127.0.0.1:28440", "server_name": "localhost",
    "state_dir": str(d / "state"), "backup_dir": str(d / "backup"), "exchange_dir": str(d / "exchange"),
    "tls_dir": str(d / "tls"), "scratch_dir": str(d / "scratch"), "libraries": {"demo": str(d / "media")},
    "backup_interval_seconds": 3600,
    "enrollment": {"listen": "127.0.0.1:28441", "enroll_address": "127.0.0.1:28441", "api_address": "127.0.0.1:28440",
                   "per_ip_per_minute": 600, "ip_failure_limit": 1000},
}
(d / "config").write_text(json.dumps(cfg))
cfg["bootstrap_file"] = str(d / "bootstrap.json")
(d / "init-config").write_text(json.dumps(cfg))
PY
NEPTONE_CONFIG="$d/init-config" "$d/bin/api" init >/dev/null
printf 'demo\n' >"$d/media/.neptone-library"
mkdir "$d/media/Fixture Book"
ffmpeg -nostdin -v error -f lavfi -i 'sine=frequency=440:duration=8' -metadata title="Fixture Book" -metadata track=1 -c:a aac -b:a 96k "$d/media/Fixture Book/01.m4a"
ffmpeg -nostdin -v error -f lavfi -i 'sine=frequency=220:duration=8' -metadata title="Fixture Book" -metadata track=2 -c:a libmp3lame "$d/media/Fixture Book/02.mp3"
NEPTONE_CONFIG="$d/config" "$d/bin/indexer" -ffprobe "$(command -v ffprobe)" -ffmpeg "$(command -v ffmpeg)" 2>"$d/indexer.log" || { cat "$d/indexer.log" >&2; exit 1; }

log "start neptone-api"
NEPTONE_CONFIG="$d/config" "$d/bin/api" serve >"$d/server.log" 2>&1 &
pids+=($!)
for _ in $(seq 1 60); do
  NEPTONE_CONFIG="$d/config" "$d/bin/api" probe readiness >/dev/null 2>&1 && break
  kill -0 "${pids[0]}" 2>/dev/null || { cat "$d/server.log" >&2; exit 1; }
  sleep 0.25
done
NEPTONE_CONFIG="$d/config" "$d/bin/api" probe readiness >/dev/null
ctl() { "$d/bin/player" -tls "$d/operator" -name localhost -endpoint 127.0.0.1:28440 "$@"; }
printf '{"display_name":"Integration","id":"listener"}\n' | ctl post /v1/admin/accounts >/dev/null
printf '{"libraries":["demo"]}\n' | ctl put /v1/admin/accounts/listener/grants >/dev/null

log "start neptone-testbed"
"$d/bin/testbed" -server-ca "$d/tls/server-ca.pem" -player "$d/bin/player" -operator-tls "$d/operator" \
  -api 127.0.0.1:28440 -account listener 2>"$d/testbed.log" &
pids+=($!)
for _ in $(seq 1 40); do curl -sf http://127.0.0.1:28449/weak >/dev/null && break; sleep 0.25; done
# A sample code, for a human to paste (launch argument -enrollmentPayload or the paste field).
curl -sf -X POST "http://127.0.0.1:28449/enrollments?label=manual" | python3 -c 'import json,sys; print("enrollment text:", json.load(sys.stdin)["qr_payload"])'

if [[ "${KEEP:-0}" == 1 ]]; then
  echo "server running (logs in $d); Ctrl-C to stop"
  wait
fi

log "build and run the integration suite on $simulator"
cd "$root"
"$here/build-xcframework.sh"
destination="platform=iOS Simulator,name=$simulator"
[[ "$simulator" =~ ^[0-9A-F-]{36}$ ]] && destination="id=$simulator"
set +e
TEST_RUNNER_NEPTONE_TESTBED=http://127.0.0.1:28449 xcodebuild test \
  -project Neptone.xcodeproj -scheme Neptone -destination "$destination" \
  -derivedDataPath "$root/.derivedData" \
  -only-testing:NeptoneTests/TransportIntegrationTests 2>&1 | tee "$d/xcodebuild.log" | grep -E '^(integration:|✔|✘|◇ Test run)|error:'
status=${PIPESTATUS[0]}
set -e
if [[ $status != 0 ]]; then
  echo "--- server log (tail)"; tail -40 "$d/server.log"
  echo "--- testbed log"; cat "$d/testbed.log"
  exit "$status"
fi
echo "PASS: enrollment, /v1/me, range reads, download stream, AVPlayer (both paths), renewal, revocation, weak-server refusals"
