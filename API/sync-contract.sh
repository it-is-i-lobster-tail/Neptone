#!/usr/bin/env bash
# Copies the NeptoneD API contract into this repo and records where it came from.
#
#   API/sync-contract.sh [path-to-NeptoneD-checkout]
#
# Default source: $NEPTONED_REPO, else ../NeptoneD next to this repository. After syncing,
# run API/generate.sh and commit the contract, CONTRACT_SOURCE and the generated code together.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
source_repo="${1:-${NEPTONED_REPO:-$here/../../NeptoneD}}"
source_repo="$(cd "$source_repo" && pwd)"
contract="$source_repo/api/neptone.yaml"
[[ -f "$contract" ]] || { echo "No contract at $contract" >&2; exit 1; }

commit="$(git -C "$source_repo" rev-parse HEAD)"
branch="$(git -C "$source_repo" rev-parse --abbrev-ref HEAD)"
dirty=""
if ! git -C "$source_repo" diff --quiet -- api/neptone.yaml || ! git -C "$source_repo" diff --cached --quiet -- api/neptone.yaml; then
    dirty=" (uncommitted changes)"
fi

cp "$contract" "$here/neptone.yaml"
cat > "$here/CONTRACT_SOURCE" <<SOURCE
repository: NeptoneD
commit: $commit$dirty
branch: $branch
sha256: $(shasum -a 256 "$here/neptone.yaml" | cut -d' ' -f1)
SOURCE
echo "Synced api/neptone.yaml from $branch@${commit:0:12}$dirty"
