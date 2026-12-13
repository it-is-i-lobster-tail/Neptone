#!/usr/bin/env bash
# Reusable runner for the Neptone PQC transport spike.
#
#   ./run-spike.sh            # everything: build, certs, media, xcframework, server, simulator tests
#   ./run-spike.sh build      # Go binaries only
#   ./run-spike.sh certs      # fresh PKI under out/pki (ML-DSA-65, distinct server/client roots)
#   ./run-spike.sh media      # audio fixtures under out/media (needs ffmpeg)
#   ./run-spike.sh xcframework# Go transport as NeptoneTLS.xcframework (ios + iossimulator arm64)
#   ./run-spike.sh server     # run spike-server in the foreground (logs to stderr)
#   ./run-spike.sh test [-only-testing:...]   # start server, boot simulator, xcodebuild test
#   ./run-spike.sh hostapp    # swiftc-built host app: ATS for loopback, Keychain/SEP, background proxy
#   (NIOProbe/: option (b) swift-nio-ssl probe — see RESULT.md for how to run it)
#
# Outputs (all git-ignored): out/, build/, DerivedData/.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/out"
BUILD="$HERE/build"
DERIVED="$HERE/DerivedData"
SIM_UDID="BF963E6E-E9BF-4D73-A35E-A5F158C68DF9"   # "Neptone • iPhone 13 mini" — only this device
NEPTONED="${NEPTONED:-/Users/brendon/repos/NeptoneD}"
export GOTOOLCHAIN="${GOTOOLCHAIN:-go1.27.5}"
BASE_PORT="${BASE_PORT:-8440}"
SERVER_NAME="${SERVER_NAME:-localhost}"   # physical-device test: your Mac's mDNS name, e.g. brendons-mac.local
BIND="${BIND:-127.0.0.1}"                 # physical-device test: your Mac's LAN IP

log() { printf '\n== %s\n' "$*" >&2; }

check_verbatim() {
  if [[ -d "$NEPTONED/internal/transport" ]]; then
    for f in internal/transport/tls.go internal/transport/pki.go internal/transport/tls_test.go cmd/neptone-pki/main.go; do
      if ! cmp -s "$NEPTONED/$f" "$HERE/server/$f"; then
        echo "WARNING: server/$f differs from $NEPTONED/$f (NeptoneD moved on; re-copy and re-run)" >&2
      fi
    done
  fi
}

build_go() {
  log "go build ($GOTOOLCHAIN)"
  check_verbatim
  mkdir -p "$BUILD/bin"
  (cd "$HERE/server" && go test ./internal/transport/ && \
    go build -o "$BUILD/bin/neptone-pki" ./cmd/neptone-pki && \
    go build -o "$BUILD/bin/spike-server" ./cmd/spike-server)
}

gen_certs() {
  log "generating PKI in $OUT/pki"
  local P="$OUT/pki" PKI="$BUILD/bin/neptone-pki"
  rm -rf "$P"; mkdir -p "$P"
  "$PKI" ca -role server -dir "$P/server-ca"
  "$PKI" ca -role client -dir "$P/client-ca"
  # Server leaf: localhost DNS SAN, serverAuth EKU.
  "$PKI" csr -role server -name "$SERVER_NAME" -dir "$P/server-req" >/dev/null
  mkdir -p "$P/server"
  "$PKI" sign -role server -name "$SERVER_NAME" -ca "$P/server-ca" -csr "$P/server-req/request.pem" -out "$P/server/cert.pem" -hours 168 >/dev/null
  cp "$P/server-req/key.pem" "$P/server/key.pem"
  # A Go-generated client credential (used to cross-check CryptoKit <-> Go key formats).
  "$PKI" csr -role client -name urn:neptone:device:go-fixture -dir "$P/client-go" >/dev/null
  "$PKI" sign -role client -name urn:neptone:device:go-fixture -ca "$P/client-ca" -csr "$P/client-go/request.pem" -out "$P/client-go/cert.pem" -hours 168 >/dev/null
  # PKCS#12 of the ML-DSA client identity (test-only password) for the SecPKCS12Import probe.
  openssl pkcs12 -export -inkey "$P/client-go/key.pem" -in "$P/client-go/cert.pem" -certfile "$P/client-ca/ca.pem" \
    -out "$P/client-go/client.p12" -passout pass:spike-test 2>/dev/null || echo "openssl could not build ML-DSA PKCS#12" >&2
  openssl x509 -in "$P/server/cert.pem" -noout -text 2>/dev/null | grep -E "Signature Algorithm|DNS:|Public Key Algorithm" | sort -u >&2 || true
}

gen_media() {
  log "generating audio fixtures in $OUT/media"
  local M="$OUT/media"; mkdir -p "$M"
  # 30 s stepped tone: frequency = 300 + 50*floor(t) Hz with continuous phase,
  # so the decoded frequency identifies the second you are in (seek-accuracy probe).
  local SRC="$M/source.wav"
  ffmpeg -hide_banner -loglevel error -y -f lavfi \
    -i "aevalsrc='0.5*sin(2*PI*(300*t+50*(floor(t)*(floor(t)-1)/2+floor(t)*(t-floor(t)))))':s=48000:d=30" \
    -ac 2 "$SRC"
  local F="-hide_banner -loglevel error -y -i $SRC"
  ffmpeg $F -c:a aac -b:a 128k "$M/aac_lc.m4a"
  # ffmpeg 9.1 cannot encode HE-AAC (aac_at rejects the profile) nor mux Opus
  # into CAF ("muxing codec currently unsupported"), so Apple's afconvert is used.
  afconvert -f m4af -d aach -b 48000 "$SRC" "$M/he_aac.m4a"
  afconvert -f m4af -d aacp -b 32000 "$SRC" "$M/he_aac_v2.m4a"
  afconvert -f caff -d opus -b 96000 "$SRC" "$M/opus.caf"
  ffmpeg $F -ar 44100 -c:a libmp3lame -b:a 128k "$M/mp3.mp3"
  ffmpeg $F -c:a libopus -b:a 96k "$M/opus.ogg"
  ffmpeg $F -c:a libopus -b:a 96k -f mp4 "$M/opus_mp4.mp4"
  ffmpeg $F -c:a flac "$M/flac.flac"
  ffmpeg $F -c:a alac "$M/alac.m4a"
  ffmpeg $F -c:a flac -f mp4 "$M/flac_mp4.mp4" 2>/dev/null || true
  ls -la "$M" >&2
}

build_xcframework() {
  log "building NeptoneTLS.xcframework (go c-archive, ios/arm64 + iossimulator/arm64)"
  local X="$BUILD/xc"; rm -rf "$X" "$BUILD/NeptoneTLS.xcframework"; mkdir -p "$X/ios" "$X/sim"
  local DEV_SDK SIM_SDK CC_BIN
  DEV_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
  SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  CC_BIN="$(xcrun --sdk iphoneos --find clang)"
  local FLAGS=(-trimpath -buildmode=c-archive -ldflags="-s -w")
  (cd "$HERE/server" && \
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$CC_BIN" \
      CGO_CFLAGS="-isysroot $DEV_SDK -arch arm64 -miphoneos-version-min=26.0 -fembed-bitcode=off" \
      CGO_LDFLAGS="-isysroot $DEV_SDK -arch arm64 -miphoneos-version-min=26.0" \
      go build "${FLAGS[@]}" -o "$X/ios/libneptonetls.a" ./mobile/neptonetls && \
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$CC_BIN" \
      CGO_CFLAGS="-isysroot $SIM_SDK -arch arm64 -mios-simulator-version-min=26.0 -target arm64-apple-ios26.0-simulator" \
      CGO_LDFLAGS="-isysroot $SIM_SDK -arch arm64 -mios-simulator-version-min=26.0 -target arm64-apple-ios26.0-simulator" \
      go build -tags ios_simulator "${FLAGS[@]}" -o "$X/sim/libneptonetls.a" ./mobile/neptonetls)
  for d in ios sim; do
    mkdir -p "$X/$d/include"
    cp "$X/$d/libneptonetls.h" "$X/$d/include/libneptonetls.h"
    cp "$HERE/server/mobile/neptonetls/neptonetls_callbacks.h" "$X/$d/include/"
    cat > "$X/$d/include/module.modulemap" <<'EOF'
module NeptoneTLSC {
    header "libneptonetls.h"
    link "resolv"
    export *
}
EOF
  done
  xcodebuild -create-xcframework \
    -library "$X/ios/libneptonetls.a" -headers "$X/ios/include" \
    -library "$X/sim/libneptonetls.a" -headers "$X/sim/include" \
    -output "$BUILD/NeptoneTLS.xcframework" >/dev/null
  ls -la "$X/ios/libneptonetls.a" "$X/sim/libneptonetls.a" >&2
}

build_hostapp() {
  # $1 = variant: local (NSAllowsLocalNetworking + audio background mode) | nolocal (no ATS keys)
  local V="$1" APP="$BUILD/host-$1/SpikeHost.app" SIM_SDK BID="app.neptone.spike.host.$1"
  SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  rm -rf "$APP"; mkdir -p "$APP"
  local ATS=""
  [[ "$V" == local ]] && ATS="<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>"
  cat > "$APP/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$BID</string>
<key>CFBundleExecutable</key><string>SpikeHost</string>
<key>CFBundleName</key><string>SpikeHost</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>26.0</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
<key>UIDeviceFamily</key><array><integer>1</integer></array>
<key>UILaunchScreen</key><dict/>
<key>UIBackgroundModes</key><array><string>audio</string></array>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/>
<key>UISceneConfigurations</key><dict><key>UIWindowSceneSessionRoleApplication</key><array><dict>
<key>UISceneConfigurationName</key><string>Default</string><key>UISceneDelegateClassName</key><string>SpikeHost.SceneDelegate</string>
</dict></array></dict></dict>
$ATS
</dict></plist>
EOF
  cat > "$BUILD/host-$1/ent.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>application-identifier</key><string>SPIKE00000.$BID</string>
<key>keychain-access-groups</key><array><string>SPIKE00000.$BID</string></array>
</dict></plist>
EOF
  xcrun --sdk iphonesimulator swiftc -swift-version 5 -O -target arm64-apple-ios26.0-simulator -sdk "$SIM_SDK" -module-name SpikeHost \
    -I "$BUILD/xc/sim/include" \
    "$HERE/HostApp/main.swift" "$HERE"/Sources/PQCTransportSpike/*.swift \
    "$BUILD/xc/sim/libneptonetls.a" -lresolv -framework Security -framework CoreFoundation \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$BUILD/host-$1/ent.plist" \
    -o "$APP/SpikeHost"
  # The simulator refuses to spawn ("Launchd job spawn failed", EPERM) an app whose
  # *code signature* carries a made-up application-identifier; like Xcode, embed
  # simulated entitlements in a __TEXT,__entitlements section instead.
  codesign --force -s - "$APP" 2>/dev/null
  xcrun simctl install "$SIM_UDID" "$APP"
}

run_hostapp() {
  log "host app probes (ATS, Keychain/SEP persistence, background loopback proxy)"
  build_hostapp nolocal; build_hostapp local
  export SIMCTL_CHILD_SPIKE_BASE_PORT="$BASE_PORT"
  SIMCTL_CHILD_SPIKE_SERVER_CA_B64="$(base64 < "$OUT/pki/server-ca/ca.pem" | tr -d '\n')"; export SIMCTL_CHILD_SPIKE_SERVER_CA_B64
  local H="$OUT/host"; rm -rf "$H"; mkdir -p "$H"
  for v in nolocal local; do
    local D; D="$(xcrun simctl get_app_container "$SIM_UDID" "app.neptone.spike.host.$v" data)/Documents"
    rm -f "$D"/host-*.log
    xcrun simctl launch --terminate-running-process "$SIM_UDID" "app.neptone.spike.host.$v" ats >/dev/null
    for _ in $(seq 1 200); do grep -q DONE "$D/host-ats.log" 2>/dev/null && break; sleep 0.1; done
    cp "$D/host-ats.log" "$H/ats-$v.log" 2>/dev/null || echo "no ATS log for $v" >&2
    sed "s/^/[$v] /" "$H/ats-$v.log" 2>/dev/null || true
  done
  local D; D="$(xcrun simctl get_app_container "$SIM_UDID" app.neptone.spike.host.local data)/Documents"
  for m in full-audio full-silent; do
    rm -f "$D/host-proxy.txt" "$D/host-$m.log"
    xcrun simctl launch --terminate-running-process "$SIM_UDID" app.neptone.spike.host.local "$m" >/dev/null
    for _ in $(seq 1 150); do [[ -s "$D/host-proxy.txt" ]] && break; sleep 0.1; done
    PORT=""; TOKEN=""; read -r PORT TOKEN < "$D/host-proxy.txt" || true
    [[ -n "$PORT" ]] || { echo "[$m] no proxy port"; continue; }
    sleep 3
    echo "[$m] foreground curl via app proxy: $(curl -s --max-time 5 -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:$PORT/api/hello" || echo FAIL)"
    sleep 3
    xcrun simctl launch "$SIM_UDID" com.apple.Preferences >/dev/null   # backgrounds the host app
    sleep 15
    echo "[$m] curl via app proxy after 15 s in background: $(curl -s --max-time 5 -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:$PORT/api/hello" || echo "FAIL (curl exit $?)")"
    sleep 1
    cp "$D/host-$m.log" "$H/$m.log"
    grep -E "Keychain|SecureEnclave|transport up|AVPlayer|didEnter|full failed" "$H/$m.log" | sed "s/^/[$m] /"
    grep "tick" "$H/$m.log" | awk 'NR%5==1' | tail -6 | sed "s/^/[$m] /"
    xcrun simctl terminate "$SIM_UDID" app.neptone.spike.host.local 2>/dev/null || true
    xcrun simctl terminate "$SIM_UDID" com.apple.Preferences 2>/dev/null || true
  done
}

SERVER_PID=""
start_server() {
  log "starting spike-server (base port $BASE_PORT), log: $OUT/server.log"
  pkill -f "$BUILD/bin/spike-server" 2>/dev/null || true
  "$BUILD/bin/spike-server" -certs "$OUT/pki" -media "$OUT/media" -pki "$BUILD/bin/neptone-pki" -port "$BASE_PORT" -name "$SERVER_NAME" -bind "$BIND" >"$OUT/server.log" 2>&1 &
  SERVER_PID=$!
  trap 'kill $SERVER_PID 2>/dev/null || true' EXIT
  for _ in $(seq 1 50); do grep -q "\[strict\] listening" "$OUT/server.log" 2>/dev/null && return; sleep 0.1; done
  cat "$OUT/server.log"; echo "server failed to start" >&2; exit 1
}

boot_sim() {
  log "booting simulator $SIM_UDID"
  xcrun simctl bootstatus "$SIM_UDID" -b >/dev/null
}

run_tests() {
  log "xcodebuild test on $SIM_UDID"
  # TEST_RUNNER_* variables are forwarded into the test process without the prefix.
  export TEST_RUNNER_SPIKE_OUT="$OUT"
  export TEST_RUNNER_SPIKE_BASE_PORT="$BASE_PORT"
  set -o pipefail
  (cd "$HERE" && xcodebuild test \
      -scheme PQCTransportSpike \
      -destination "platform=iOS Simulator,id=$SIM_UDID" \
      -derivedDataPath "$DERIVED" \
      -resultBundlePath "$OUT/TestResults-$(date +%Y%m%d-%H%M%S).xcresult" \
      "$@" 2>&1 | tee "$OUT/xcodebuild-test.log" | grep -E "Test Case|error:|SPIKE|passed|failed|\*\* TEST" )
}

cmd="${1:-all}"; shift || true
mkdir -p "$OUT"
case "$cmd" in
  build) build_go ;;
  certs) gen_certs ;;
  media) gen_media ;;
  xcframework) build_xcframework ;;
  server) "$BUILD/bin/spike-server" -certs "$OUT/pki" -media "$OUT/media" -pki "$BUILD/bin/neptone-pki" -port "$BASE_PORT" -name "$SERVER_NAME" -bind "$BIND" ;;
  test) build_go; start_server; boot_sim; run_tests "$@" ;;
  hostapp) build_go; start_server; boot_sim; run_hostapp ;;
  all) build_go; gen_certs; gen_media; build_xcframework; start_server; boot_sim; run_tests "$@"; run_hostapp ;;
  *) echo "unknown command $cmd" >&2; exit 2 ;;
esac
