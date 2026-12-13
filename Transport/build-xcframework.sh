#!/usr/bin/env bash
# Builds Transport/build/NeptoneTLS.xcframework from Transport/go (device and simulator
# slices, arm64) with a pinned Go toolchain and deterministic flags.
#
#   Transport/build-xcframework.sh            build if any input changed (fast no-op otherwise)
#   Transport/build-xcframework.sh --force    always rebuild
#   Transport/build-xcframework.sh --test     also run the Go tests first
#
# Xcode runs this from the "NeptoneTLS" aggregate target before compiling the app, and CI
# runs it explicitly. Requires Go >= 1.21 on PATH (it fetches go1.27.5 itself via
# GOTOOLCHAIN, verified against the Go checksum database) and Xcode's iOS SDKs.
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin:$HOME/go/bin:$HOME/sdk/go/bin:$PATH"
here="$(cd "$(dirname "$0")" && pwd)"
GO_VERSION="go1.27.5"
MIN_IOS="26.0"
out="$here/build"
xcf="$out/NeptoneTLS.xcframework"
force=0; run_tests=0
for a in "$@"; do
  case "$a" in
    --force) force=1 ;;
    --test) run_tests=1 ;;
    *) echo "unknown option $a" >&2; exit 2 ;;
  esac
done
# Xcode's build environment sets SDK/arch variables that would leak into cgo.
unset SDKROOT IPHONEOS_DEPLOYMENT_TARGET ARCHS CC CXX LD CFLAGS LDFLAGS 2>/dev/null || true

command -v go >/dev/null || { echo "error: Go is not installed (brew install go). It is needed to build NeptoneTLS.xcframework." >&2; exit 1; }
"$here/check-transport.sh" >/dev/null || { "$here/check-transport.sh"; exit 1; }

export GOTOOLCHAIN="$GO_VERSION" GOFLAGS="-mod=mod" GOWORK=off
# Deterministic archives: Apple ar/ranlib otherwise stamp the symbol table with the time.
export ZERO_AR_DATE=1
dev_sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
sim_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
clang="$(xcrun --sdk iphoneos --find clang)"

# Inputs that determine the output: Go sources, toolchain, SDKs, this script.
stamp="$( { (cd "$here/go" && find . -path ./cmd -prune -o -type f \( -name '*.go' -o -name '*.h' -o -name go.mod -o -name go.sum \) -not -name '*_test.go' -print | LC_ALL=C sort | xargs shasum -a 256);
            echo "$GO_VERSION $MIN_IOS"; xcrun --sdk iphoneos --show-sdk-build-version; xcrun --sdk iphonesimulator --show-sdk-build-version;
            "$clang" --version | head -1; shasum -a 256 "$0"; } | shasum -a 256 | cut -d' ' -f1)"
if [[ $force == 0 && -f "$xcf/.stamp" && "$(cat "$xcf/.stamp")" == "$stamp" ]]; then
  echo "NeptoneTLS.xcframework is up to date"
  exit 0
fi

if [[ $run_tests == 1 ]]; then
  (cd "$here/go" && go test -count=1 ./...)
fi

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
build_slice() { # name sdk target extra-tags
  local name="$1" sdk="$2" target="$3" tags="$4"
  mkdir -p "$work/$name/include"
  (cd "$here/go" && \
    CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$clang" \
    CGO_CFLAGS="-isysroot $sdk -target $target -O2 -fno-common" \
    CGO_LDFLAGS="-isysroot $sdk -target $target" \
    go build -tags "$tags" -trimpath -buildvcs=false -buildmode=c-archive \
      -ldflags="-s -w -buildid=" -o "$work/$name/libneptonetls.a" ./mobile/neptonetls)
  mv "$work/$name/libneptonetls.h" "$work/$name/include/libneptonetls.h"
  cp "$here/go/mobile/neptonetls/neptonetls_callbacks.h" "$work/$name/include/"
  cat > "$work/$name/include/module.modulemap" <<'MAP'
module NeptoneTLSC {
    header "libneptonetls.h"
    link "resolv"
    export *
}
MAP
}
echo "building NeptoneTLS.xcframework with $GO_VERSION (device + simulator, arm64)"
build_slice ios "$dev_sdk" "arm64-apple-ios$MIN_IOS" ""
build_slice sim "$sim_sdk" "arm64-apple-ios$MIN_IOS-simulator" "ios_simulator"

rm -rf "$xcf"; mkdir -p "$out"
xcodebuild -create-xcframework \
  -library "$work/ios/libneptonetls.a" -headers "$work/ios/include" \
  -library "$work/sim/libneptonetls.a" -headers "$work/sim/include" \
  -output "$xcf" >/dev/null
echo "$stamp" > "$xcf/.stamp"
for s in ios sim; do echo "  $s: $(shasum -a 256 "$work/$s/libneptonetls.a" | cut -c1-16)  $(du -h "$work/$s/libneptonetls.a" | cut -f1)"; done
echo "wrote $xcf"
