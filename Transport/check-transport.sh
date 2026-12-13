#!/usr/bin/env bash
# Fails if Transport/go/internal/transport differs from the manifest written by
# sync-transport.sh (a hand edit, a missing file or an extra file).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
manifest="$here/TRANSPORT_SOURCE"
[[ -f "$manifest" ]] || { echo "check-transport: $manifest missing" >&2; exit 1; }
expected="$(sed -n 's/^  \([0-9a-f]\{64\}\)  \(internal\/transport\/.*\)$/\1  \2/p' "$manifest")"
actual="$(cd "$here/go" && find internal/transport -type f | LC_ALL=C sort | while read -r f; do
  echo "$(shasum -a 256 "$f" | cut -d' ' -f1)  $f"; done)"
if [[ "$expected" != "$actual" ]]; then
  echo "check-transport: Transport/go/internal/transport is not the verbatim NeptoneD copy recorded in TRANSPORT_SOURCE." >&2
  diff <(echo "$expected") <(echo "$actual") >&2 || true
  echo "Do not edit it by hand; rerun Transport/sync-transport.sh." >&2
  exit 1
fi
echo "check-transport: internal/transport matches $(sed -n 's/^source_commit: //p' "$manifest" | cut -c1-12) ($(echo "$actual" | wc -l | tr -d ' ') files)"
