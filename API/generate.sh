#!/usr/bin/env bash
# Regenerates the checked-in Swift client from API/neptone.yaml with the generator version
# pinned in API/Tools/Package.swift.
#
#   API/generate.sh           regenerate
#   API/generate.sh --check   fail if the checked-in code is out of date (used by CI)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../Neptone/Core/API/Generated"
tools="$here/Tools"

swift build --package-path "$tools" -c release --product swift-openapi-generator >/dev/null
generator="$(swift build --package-path "$tools" -c release --show-bin-path)/swift-openapi-generator"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
# Fields the app tolerates missing (see relax-required.py); the contract itself stays verbatim.
python3 -I "$here/relax-required.py" "$here/neptone.yaml" "$scratch/contract.yaml"
"$generator" generate "$scratch/contract.yaml" \
    --config "$here/openapi-generator-config.yaml" \
    --output-directory "$scratch" >/dev/null 2>"$scratch.log" || { cat "$scratch.log" >&2; exit 1; }
rm -f "$scratch.log"
# Unknown enum values and item kinds from a newer server must not fail a whole response.
python3 -I "$here/tolerate-unknown.py" "$scratch"/*.swift

# Grep for the contract digest, so a contract change without regeneration is caught too.
digest="$(shasum -a 256 "$here/neptone.yaml" | cut -d' ' -f1)"
files=()
for path in "$scratch"/*.swift; do files+=("$(basename "$path")"); done
for file in "${files[@]}"; do
    { echo "// Generated from API/neptone.yaml (sha256 $digest) by API/generate.sh. Do not edit."
      echo "// swiftlint:disable all"
      cat "$scratch/$file"; } > "$scratch/$file.tmp"
    mv "$scratch/$file.tmp" "$scratch/$file"
done

if [[ "${1:-}" == "--check" ]]; then
    for file in "${files[@]}"; do
        if ! cmp -s "$scratch/$file" "$out/$file"; then
            echo "Neptone/Core/API/Generated/$file is out of date: run API/generate.sh" >&2
            exit 1
        fi
    done
    extra="$(cd "$out" && ls *.swift | grep -vxF -f <(printf '%s\n' "${files[@]}") || true)"
    [[ -z "$extra" ]] || { echo "Stale generated files: $extra" >&2; exit 1; }
    echo "Generated client is current."
else
    rm -rf "$out" && mkdir -p "$out"
    for file in "${files[@]}"; do cp "$scratch/$file" "$out/"; done
    echo "Wrote ${#files[@]} files ($(cat "$out"/*.swift | wc -l | tr -d ' ') lines) to Neptone/Core/API/Generated"
fi
