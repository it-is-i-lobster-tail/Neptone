#!/usr/bin/env bash
set -euo pipefail

# Bootstrap Go before Xcode builds the NeptoneTLS aggregate target.
if ! command -v go >/dev/null; then
  brew install go
fi

# Fetch and verify the transport toolchain while still in the setup phase.
cd "$(dirname "$0")/../Transport/go"
GOTOOLCHAIN=go1.27.5 GOWORK=off go version
