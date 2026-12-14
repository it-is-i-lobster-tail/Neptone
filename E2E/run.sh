#!/usr/bin/env bash
# The acceptance test for the whole project: the real app on two simulators against the real
# NeptoneD docker compose stack.
#
#   E2E/run.sh            stack up -> build -> live UI suite on both simulators -> collect -> down
#   KEEP=1 E2E/run.sh     leave the stack and control running afterwards
#   SKIP_IMAGES=1 ...     reuse the iose2e images if they exist
#   ONLY=E03_Audiobook,E06_Downloads ...   run some scenario classes only
#   SIMULATORS="Neptone E2E • iPhone 13 mini" ...   one simulator (primary role), or two, ;-separated
#
# The default pair is dedicated to this suite ("Neptone E2E • iPhone 17 Pro Max" and
# "Neptone E2E • iPhone 13 mini", created on first use with the same device types and the
# newest iOS runtime): other UI test runs installing Neptone on a shared simulator terminate
# this suite's runner mid-test.
#
# Results go to E2E/results/<run>/: one .xcresult per simulator, exported screenshots,
# summary.txt, server logs (compose), control.log and tls-evidence.jsonl.
#
# Each run uses a fresh neptone-iose2e-* project on loopback ports 58443-58445; the API is
# advertised through E2E/control.py's relay on 58447 (TLS evidence, airplane mode), and the
# UI tests reach control.py on 58446. Cleanup targets this run alone.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/go/bin"
IFS=';' read -r -a simulators <<<"${SIMULATORS:-Neptone E2E • iPhone 17 Pro Max;Neptone E2E • iPhone 13 mini}"
roles=(primary secondary)
run_id="${E2E_RUN:-$(date +%m%d%H%M)}"
[[ $run_id =~ ^[[:alnum:]_-]+$ ]] || { echo "Invalid E2E_RUN" >&2; exit 2; }
out="$here/results/$run_id"
# Compose owns all state, including PKI and backup volumes, for one run.
export E2E_STACK_ID
E2E_STACK_ID=$(openssl rand -hex 8)
[[ -z ${E2E_IMAGE_SUFFIX:-} || $E2E_IMAGE_SUFFIX =~ ^[a-z0-9]+$ ]] || exit 2
export E2E_STORAGE=${E2E_STORAGE:-sqlite}
case "$E2E_STORAGE" in
  sqlite) api_image="neptone-api:iose2e${E2E_IMAGE_SUFFIX:-}" ;;
  postgresql) api_image="neptone-api-postgres:iose2e${E2E_IMAGE_SUFFIX:-}" ;;
  *) echo "E2E_STORAGE must be sqlite or postgresql" >&2; exit 2 ;;
esac
control_port=58446 relay_port=58447
dev_out="$here/.build/neptoned/deploy/compose/.dev"
classes=(E01_SignInAndLibrary E02_Music E03_Audiobook E04_Podcast E05_TwoDevices E06_Downloads
         E07_Grants E08_Revocation E09_AccountDisabled E10_ServerRestart E11_Renewal E12_WeakServer)
[[ -n ${ONLY:-} ]] && IFS=',' read -r -a classes <<<"$ONLY"

for tool in docker go python3 xcodebuild xcrun openssl rsync; do
  command -v "$tool" >/dev/null || { echo "e2e: $tool is required" >&2; exit 1; }
done
runtime=$(xcrun simctl list runtimes available | sed -n 's/^iOS .* - \(com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]*\)$/\1/p' | tail -1)
for sim in "${simulators[@]}"; do
  if ! grep -qF "$sim (" < <(xcrun simctl list devices available); then
    case "$sim" in
      "Neptone E2E • iPhone 17 Pro Max") xcrun simctl create "$sim" com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max "$runtime" >/dev/null ;;
      "Neptone E2E • iPhone 13 mini") xcrun simctl create "$sim" com.apple.CoreSimulator.SimDeviceType.iPhone-13-mini "$runtime" >/dev/null ;;
      *) echo "e2e: no simulator named '$sim'" >&2; exit 1 ;;
    esac
  fi
done
for port in $control_port $relay_port; do
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "e2e: port $port is in use (another run?)" >&2; exit 1
  fi
done
mkdir -p "$out"
log() { printf '\n== %s  %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$out/run.log"; }
control_pid=""
started_stack=0
# shellcheck disable=SC2329 # EXIT handler
cleanup() {
  status=$?
  log "collect server logs"
  if (( started_stack )); then "$here/stack.sh" logs "$out/server" >/dev/null 2>&1 || true; fi
  cp "$here/.build/control-$run_id/tls-evidence.jsonl" "$out/" 2>/dev/null || true
  if [[ ${KEEP:-0} != 1 ]]; then
    if [[ -n $control_pid ]]; then
      kill "$control_pid" 2>/dev/null || true
      wait "$control_pid" 2>/dev/null || true
    fi
    log "stack down"
    if (( started_stack )); then "$here/stack.sh" clean >/dev/null 2>&1 || echo "Cleanup failed for neptone-iose2e-$E2E_STACK_ID" >&2; fi
  else
    echo "KEEP=1: stack and control (pid $control_pid) left running. Use E2E_STORAGE=$E2E_STORAGE E2E_STACK_ID=$E2E_STACK_ID E2E/stack.sh clean"
  fi
  echo "results: $out"
  exit "$status"
}
trap cleanup EXIT

log "NeptoneD: copy $(git -C "${NEPTONED_DIR:-$HOME/repos/NeptoneD/.worktrees/integration}" rev-parse --short HEAD), images"
"$here/stack.sh" sync
app_revision=$(git -C "$root" rev-parse HEAD)
if [[ -n $(git -C "$root" status --porcelain --untracked-files=normal) ]]; then
  app_revision="$app_revision-dirty"
fi
printf 'app=%s\nbackend_checkout=%s\n' "$app_revision" "$(cat "$here/.build/neptoned.rev")" >"$out/revisions.txt"
printf 'storage=%s\n' "$E2E_STORAGE" >>"$out/revisions.txt"
if [[ ${SKIP_IMAGES:-0} == 1 ]] && docker image inspect "$api_image" >/dev/null 2>&1; then
  echo "reusing neptone-*:iose2e images"
  echo "image_source=reused-unverified" >>"$out/revisions.txt"
else
  "$here/stack.sh" images >"$out/images.log" 2>&1 || { tail -30 "$out/images.log"; exit 1; }
fi

docker image inspect --format 'api_image={{.Id}}' "$api_image" >>"$out/revisions.txt"

log "control + relay (:$control_port, :$relay_port)"
python3 -I "$here/control.py" --control-port $control_port --relay-port $relay_port \
  --dev-out "$dev_out" --log-dir "$here/.build/control-$run_id" >"$out/control.log" 2>&1 &
control_pid=$!
for _ in $(seq 1 20); do curl -sf "http://127.0.0.1:$control_port/health" >/dev/null && break; sleep 0.5; done

log "stack up (compose project neptone-iose2e-$E2E_STACK_ID)"
start=$(date +%s)
started_stack=1
"$here/stack.sh" up >"$out/stack-up.log" 2>&1 || { tail -40 "$out/stack-up.log"; exit 1; }
echo "stack up in $(( $(date +%s) - start )) s"

log "build the app and the UI tests (Debug: the paste hook is debug-only)"
cd "$root"
"$root/Transport/build-xcframework.sh" >"$out/xcframework.log" 2>&1
derived="$here/.build/DerivedData"
xcodebuild build-for-testing -project Neptone.xcodeproj -scheme Neptone \
  -destination "generic/platform=iOS Simulator" ARCHS=arm64 -derivedDataPath "$derived" >"$out/build.log" 2>&1 \
  || { grep -E "error:" "$out/build.log" | head -20; exit 1; }

only=()
for c in "${classes[@]}"; do only+=("-only-testing:NeptoneUITests/$c"); done
overall=0
for i in "${!simulators[@]}"; do
  sim="${simulators[$i]}" role="${roles[$i]:-secondary}"
  log "live UI suite on '$sim' ($role)"
  bundle="$out/${role}.xcresult"
  started=$(date +%s)
  set +e
  TEST_RUNNER_E2E_CONTROL="http://127.0.0.1:$control_port" TEST_RUNNER_E2E_RUN="$run_id" TEST_RUNNER_E2E_ROLE="$role" \
    xcodebuild test-without-building -project Neptone.xcodeproj -scheme Neptone \
    -destination "platform=iOS Simulator,name=$sim" -parallel-testing-enabled NO -derivedDataPath "$derived" \
    -resultBundlePath "$bundle" "${only[@]}" >"$out/${role}.log" 2>&1
  status=$?
  set -e
  echo "$sim: exit $status in $(( $(date +%s) - started )) s" | tee -a "$out/run.log"
  grep -E "Test Case .*(passed|failed|skipped)|expected failure" "$out/${role}.log" | sed 's/^/  /' | tee -a "$out/run.log" || true
  (( status == 0 )) || overall=1
  mkdir -p "$out/screenshots-$role"
  xcrun xcresulttool export attachments --path "$bundle" --output-path "$out/screenshots-$role" >/dev/null 2>&1 || true
done

python3 -I - "$out" <<'PY' | tee "$out/summary.txt"
import json, pathlib, re, sys
out = pathlib.Path(sys.argv[1])
for log in sorted(out.glob("*.log")):
    if log.stem not in ("primary", "secondary"):
        continue
    print("[%s]" % log.stem)
    text = log.read_text(errors="replace")
    for m in re.finditer(r"Test Case '-\[NeptoneUITests\.(\w+) (\w+)\]' (passed|failed|skipped) \(([\d.]+) seconds\)", text):
        cls, test, result, secs = m.groups()
        print("  %-24s %-8s %6.1f s" % (cls, result, float(secs)))
    for m in re.finditer(r"(\S+\.swift:\d+): error: -\[NeptoneUITests\.(\w+) \w+\] : (.{0,300})", text):
        print("    %s %s: %s" % (m.group(2), m.group(1).split("/")[-1], m.group(3)))
PY
exit $overall
